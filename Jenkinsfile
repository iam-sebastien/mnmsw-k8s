// CI for this repository, run by the in-cluster Jenkins (job `mnmsw-k8s-ci`, defined as code in
// platform/jenkins/values.yaml). It runs the same checks as the GitHub `validate` workflow, on the commits
// that reach `main`, on an agent pod in the `ci` namespace that exists only for the length of the run.
//
// The pod has two containers: `jnlp` (the Jenkins agent, the image the chart already uses) and `tools`
// (images/ci-tools: kubectl, helm, kubeconform, gitleaks, ruby, git), which runs every step. The tools
// image tag is derived from its Dockerfile (scripts/ci-tools-image-tag.sh); scripts/validate.sh fails if
// this file names another one. It runs as uid 1000 with no privileges and states requests and limits, which
// the cluster's admission policies and the `ci` quota ask for.
//
// After the checks it packages what the repository deploys (scripts/package-manifests.sh: the rendered
// kustomizations plus a MANIFEST.txt, one tarball per commit) and, when a credential exists, publishes it to
// Nexus (scripts/publish-to-nexus.sh). The credential is the Secret `nexus-deployer`, mounted as a file into
// the `tools` container only, and OPTIONAL: without it the pod still starts and the publish stage says it
// skips. It is not a Jenkins credential, so it is not in the Jenkins home and the controller needs no change.
//
// Every run ends with a message in the CI channel on Slack (scripts/notify-slack.sh): failed (with the stage it
// stopped in), green again after a red one, passed, unstable or aborted. Same pattern as the Nexus credential: the
// webhook is the Secret `slack-ci`, mounted as a file, OPTIONAL, read only by curl, and a Slack problem never
// changes the build result. No Jenkins plugin is involved, so the controller image and its restart are untouched.

// Runs in the `post` section, on the agent. The shell step only exists in the checked-out repository, so a build
// that fails before the checkout finishes posts nothing (the script says so in the log if it is missing).
def notifySlack(String result) {
  withEnv(["SLACK_RESULT=${result}", "SLACK_DURATION=${currentBuild.durationString.replace(' and counting', '')}"]) {
    sh 'if [ -x ./scripts/notify-slack.sh ]; then ./scripts/notify-slack.sh; else echo "Slack: no repository checked out, nothing posted."; fi'
  }
}

pipeline {
  agent {
    kubernetes {
      defaultContainer 'tools'
      yaml '''
apiVersion: v1
kind: Pod
spec:
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile: { type: RuntimeDefault }
  volumes:
    - name: nexus-deployer
      secret:
        secretName: nexus-deployer
        optional: true
        defaultMode: 0440
    - name: slack-ci
      secret:
        secretName: slack-ci
        optional: true
        defaultMode: 0440
  containers:
    - name: jnlp
      image: docker.io/jenkins/inbound-agent:3396.ve02b_5cde31b_2-5-jdk25
      resources:
        requests: { cpu: 100m, memory: 256Mi }
        limits: { cpu: 500m, memory: 512Mi }
    - name: tools
      image: ghcr.io/iam-sebastien/ci-tools:1.34.13-c7807ded6a47
      command: ["sleep"]
      args: ["infinity"]
      resources:
        requests: { cpu: 250m, memory: 512Mi }
        limits: { cpu: "1", memory: 1Gi }
      securityContext:
        allowPrivilegeEscalation: false
        capabilities: { drop: [ALL] }
      volumeMounts:
        - { name: nexus-deployer, mountPath: /run/nexus-deployer, readOnly: true }
        - { name: slack-ci, mountPath: /run/slack-ci, readOnly: true }
'''
    }
  }

  options {
    timeout(time: 25, unit: 'MINUTES')
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '20'))
  }

  stages {
    stage('Checkout') {
      steps {
        checkout scm
        sh 'git log -1 --format="%h %an: %s"'
      }
    }
    stage('Manifests and repo policies') {
      steps { sh './scripts/validate.sh' }
    }
    stage('Helm charts render and validate') {
      steps { sh './scripts/render-charts.sh' }
    }
    stage('Secret scan over the git history') {
      steps { sh 'gitleaks git --verbose --redact --no-banner --config .gitleaks.toml .' }
    }
    stage('Package the manifests') {
      steps { sh './scripts/package-manifests.sh dist' }
    }
    stage('Publish to Nexus') {
      steps {
        script {
          // The bundle is only published once the Secret exists; until then this is a visible no-op.
          if (sh(returnStatus: true, script: 'test -r /run/nexus-deployer/netrc') == 0) {
            sh 'for f in dist/mnmsw-k8s-manifests-*.tar.gz; do ./scripts/publish-to-nexus.sh "$f"; done'
          } else {
            echo 'SKIPPED: no Secret ci/nexus-deployer, so nothing is published. The bundle was built and checked; see scripts/seal-nexus-deployer.sh.'
          }
        }
      }
    }
  }

  // Order of the conditions is Jenkins' own: `fixed` runs before `success`, so `success` can tell that the
  // "back to normal" message has been sent already and not send a second one.
  post {
    fixed    { script { env.SLACK_SENT = 'true'; notifySlack('FIXED') } }
    failure  { script { env.SLACK_SENT = 'true'; notifySlack('FAILURE') } }
    unstable { script { env.SLACK_SENT = 'true'; notifySlack('UNSTABLE') } }
    aborted  { script { env.SLACK_SENT = 'true'; notifySlack('ABORTED') } }
    success  { script { if (env.SLACK_SENT != 'true') { notifySlack('SUCCESS') } } }
  }
}
