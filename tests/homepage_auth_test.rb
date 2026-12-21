#!/usr/bin/env ruby
# Rendered security contracts: routes, identity and mandatory dependencies must agree.
require 'json'
require 'minitest/autorun'
require 'open3'
require 'yaml'

class HomepageAuthTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  HOST = 'homepage.lab.internal'
  GROUP = 'platform-lab-ops-readonly'

  def render(path)
    @renders ||= {}
    @renders[path] ||= begin
      output, error, status = Open3.capture3('kubectl', 'kustomize', path, chdir: ROOT)
      assert status.success?, "#{path} failed to render: #{error}"
      YAML.load_stream(output).compact
    end
  end

  def resource(docs, kind, name)
    found = docs.find { |doc| doc['kind'] == kind && doc.dig('metadata', 'name') == name }
    refute_nil found, "missing #{kind}/#{name}"
    found
  end

  def homepage
    render('apps/homepage/overlays/prod')
  end

  def proxy
    resource(homepage, 'Deployment', 'homepage-auth').dig('spec', 'template', 'spec')
  end

  def container
    proxy.fetch('containers').find { |item| item['name'] == 'oauth2-proxy' }
  end

  def options
    container.fetch('args').map { |arg| arg.delete_prefix('--').split('=', 2) }.to_h
  end

  def realm
    resource(render('platform/identity-realm'), 'KeycloakRealmImport', 'homelab').fetch('spec')
  end

  def test_traefik_has_no_direct_homepage_route
    routes = homepage.select { |doc| doc['kind'] == 'Ingress' && doc.dig('spec', 'ingressClassName') == 'traefik' }
    assert_equal 1, routes.size
    rules = routes.first.dig('spec', 'rules')
    assert_equal [HOST], rules.map { |rule| rule['host'] }
    paths = rules.first.dig('http', 'paths')
    assert_equal ['/'], paths.map { |path| path['path'] }
    assert_equal ['homepage-auth'], paths.map { |path| path.dig('backend', 'service', 'name') }

    service = resource(homepage, 'Service', 'homepage-auth').fetch('spec')
    labels = resource(homepage, 'Deployment', 'homepage-auth').dig('spec', 'template', 'metadata', 'labels')
    assert service.fetch('selector').all? { |key, value| labels[key] == value }
    assert_equal 'ClusterIP', service['type']
    assert_equal 'http', paths.first.dig('backend', 'service', 'port', 'name')
    port = service.fetch('ports').find { |item| item['name'] == 'http' }
    target = container.fetch('ports').find { |item| item['name'] == port['targetPort'] }
    assert_equal 4180, target['containerPort']
    assert_equal 'http://homepage.platform.svc.cluster.local:3000/', options['upstream']
  end

  def test_tailscale_break_glass_remains_direct_and_private
    ingress = resource(homepage, 'Ingress', 'homepage')
    assert_equal 'tailscale', ingress.dig('spec', 'ingressClassName')
    assert_equal ['homepage'], ingress.dig('spec', 'tls', 0, 'hosts')
    assert_equal 'homepage', ingress.dig('spec', 'rules', 0, 'http', 'paths', 0, 'backend', 'service', 'name')
    refute_equal 'true', ingress.dig('metadata', 'annotations', 'tailscale.com/funnel')
    service = resource(homepage, 'Service', 'homepage')
    assert_equal 'ClusterIP', service.dig('spec', 'type')
    assert_equal 3000, service.dig('spec', 'ports', 0, 'port')
    env = homepage.find { |doc| doc['kind'] == 'ConfigMap' && doc.dig('metadata', 'name').start_with?('homepage-env-') }
    assert_includes env.dig('data', 'HOMEPAGE_ALLOWED_HOSTS').split(','), 'homepage.taila775f0.ts.net'
    refute_equal 'true', env.dig('data', 'HOMEPAGE_AUTH_ENABLED')
  end

  def test_only_the_approved_keycloak_group_can_pass
    assert_equal 'keycloak-oidc', options['provider']
    assert_equal 'https://keycloak.lab.internal/realms/homelab', options['oidc-issuer-url']
    assert_equal [GROUP], container.fetch('args').grep(/^--allowed-group=/).map { |arg| arg.split('=', 2).last }
    assert_equal 'openid profile email', options['scope'] # groups is a claim, not an installed realm scope
    assert_equal 'S256', options['code-challenge-method']
    assert_equal 'false', options['insecure-oidc-skip-nonce']
    forbidden = %w[allowed-role authenticated-emails-file htpasswd-file trusted-ip skip-auth-route skip-auth-regex]
    assert_empty options.keys & forbidden
    %w[skip-jwt-bearer-tokens skip-auth-preflight ssl-insecure-skip-verify insecure-oidc-allow-unverified-email insecure-oidc-skip-issuer-verification].each do |key|
      refute_equal 'true', options[key], "unsafe auth option: #{key}"
    end
  end

  def test_cookie_and_callback_cannot_be_widened_by_forwarded_headers
    assert_equal "https://#{HOST}/oauth2/callback", options['redirect-url']
    assert_equal 'false', options['reverse-proxy']
    refute options.key?('trusted-proxy-ip')
    refute options.key?('cookie-domain'), 'session cookies must be host-only'
    assert_equal '__Host-homepage', options['cookie-name']
    assert_equal '/', options['cookie-path']
    assert_equal 'true', options['cookie-secure']
    assert_equal 'true', options['cookie-httponly']
    assert_equal 'lax', options['cookie-samesite']
    assert_equal HOST, options['whitelist-domain']
    assert_equal 'true', options['pass-host-header']
  end

  def test_proxy_verifies_the_private_ca_and_requires_secret_files
    assert_equal '/etc/homepage-oidc/client-secret', options['client-secret-file']
    assert_equal '/etc/homepage-oidc/cookie-secret', options['cookie-secret-file']
    assert_equal '/etc/ssl/lab-ca/ca.crt', options['provider-ca-file']
    assert_equal 'true', options['use-system-trust-store']
    mounts = container.fetch('volumeMounts')
    { '/etc/homepage-oidc' => ['secret', 'secretName', 'homepage-oidc'],
      '/etc/ssl/lab-ca' => ['configMap', 'name', 'lab-ca'] }.each do |path, (kind, key, name)|
      mount = mounts.find { |item| item['mountPath'] == path }
      refute_nil mount
      assert_equal true, mount['readOnly']
      volume = proxy.fetch('volumes').find { |item| item['name'] == mount['name'] }.fetch(kind)
      assert_equal name, volume[key]
      refute_equal true, volume['optional'], "#{name} must fail closed when missing"
    end
    ns = resource(render('platform/namespaces'), 'Namespace', 'platform')
    assert_equal 'true', ns.dig('metadata', 'labels', 'trust.lab.internal/inject')
    assert_empty homepage.select { |doc| doc['kind'] == 'Secret' }
  end

  def test_proxy_has_no_kubernetes_credentials_or_privileged_runtime
    assert_equal false, proxy['automountServiceAccountToken']
    assert_equal true, proxy.dig('securityContext', 'runAsNonRoot')
    assert_equal 'RuntimeDefault', proxy.dig('securityContext', 'seccompProfile', 'type')
    assert_equal false, container.dig('securityContext', 'allowPrivilegeEscalation')
    assert_equal true, container.dig('securityContext', 'readOnlyRootFilesystem')
    assert_equal ['ALL'], container.dig('securityContext', 'capabilities', 'drop')
    assert_match(/@sha256:[0-9a-f]{64}\z/, container['image'])
    assert_equal '/ping', container.dig('livenessProbe', 'httpGet', 'path')
    assert_equal '/ready', container.dig('readinessProbe', 'httpGet', 'path')
    %w[pass-access-token pass-authorization-header pass-basic-auth pass-user-headers].each do |key|
      assert_equal 'false', options[key], "Homepage does not need identity header #{key}"
    end
  end

  def test_both_secret_consumers_have_strictly_scoped_encrypted_values
    [[homepage, 'homepage-oidc', 'platform', %w[client-secret cookie-secret]],
     [render('platform/identity-realm'), 'keycloak-homepage-client-secret', 'identity', ['HOMEPAGE_CLIENT_SECRET']]].each do |docs, name, namespace, keys|
      sealed = resource(docs, 'SealedSecret', name)
      assert_equal namespace, sealed.dig('metadata', 'namespace')
      assert_equal name, sealed.dig('spec', 'template', 'metadata', 'name')
      assert_equal namespace, sealed.dig('spec', 'template', 'metadata', 'namespace')
      assert_equal keys.sort, sealed.dig('spec', 'encryptedData').keys.sort
      %w[cluster-wide namespace-wide].each do |scope|
        refute_equal 'true', sealed.dig('metadata', 'annotations', "sealedsecrets.bitnami.com/#{scope}")
      end
      refute sealed.fetch('spec').key?('data')
      refute sealed.fetch('spec').key?('stringData')
    end
  end

  def test_realm_client_matches_proxy_and_does_not_allow_password_or_implicit_grants
    client = realm.dig('realm', 'clients').find { |item| item['clientId'] == 'homepage' }
    refute_nil client, 'missing Homepage OIDC client'
    assert_equal options['client-id'], client['clientId']
    assert_equal [options['redirect-url']], client['redirectUris']
    assert_equal ["https://#{HOST}"], client['webOrigins']
    assert_equal false, client['publicClient']
    assert_equal true, client['standardFlowEnabled']
    %w[implicitFlowEnabled directAccessGrantsEnabled serviceAccountsEnabled].each do |key|
      assert_equal false, client[key]
    end
    assert_equal 'S256', client.dig('attributes', 'pkce.code.challenge.method')
    assert_equal '${HOMEPAGE_CLIENT_SECRET}', client['secret']
    assert_equal({ 'name' => 'keycloak-homepage-client-secret', 'key' => 'HOMEPAGE_CLIENT_SECRET' },
                 realm.dig('placeholders', 'HOMEPAGE_CLIENT_SECRET', 'secret'))
    assert_includes realm.dig('realm', 'groups').map { |group| group['name'] }, GROUP
    mapper = client.fetch('protocolMappers').find { |item| item['protocolMapper'] == 'oidc-group-membership-mapper' }
    refute_nil mapper
    assert_equal 'groups', mapper.dig('config', 'claim.name')
    assert_equal 'false', mapper.dig('config', 'full.path')
    %w[id.token.claim access.token.claim userinfo.token.claim].each { |key| assert_equal 'true', mapper.dig('config', key) }
  end
end
