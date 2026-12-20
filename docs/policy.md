# Policy: production guardrails (native admission policy, Warn and Audit first)

A cluster that anyone with `kubectl` can change needs rules about what is allowed to run, and the
rules must live where the request is made, not in a wiki. This adds six of them as **native
Kubernetes admission policy**: `ValidatingAdmissionPolicy` (CEL expressions the API server evaluates
itself, GA since Kubernetes 1.30; this cluster is 1.34). They are written so that **nothing can be
rejected**: every binding warns and audits, none denies.

> **Status: written offline, compiled on the cluster, not applied.** The Argo CD Application
> `admission-policies` is manual-sync, so merging the PR only creates that Application object. On
> 2026-12-05 the rendered policies and bindings were sent to the real API server (Kubernetes 1.34) as a
> server-side dry-run: all twelve objects were accepted, so the CEL compiles and the cost budget is
> met. Nothing was stored. What the rules actually flag has not been observed yet; read [What I could
> not validate](#what-i-could-not-validate-offline) before the first sync.

## Where this sits in a request

```
kubectl apply
   -> authentication -> authorization (RBAC, see rbac.md)
   -> mutating admission        (may change the object)
   -> schema validation
   -> validating admission      Pod Security (labels in platform/namespaces)
                                ValidatingAdmissionPolicy   <-- this document
                                validating webhooks         (cert-manager, CloudNativePG, ...)
   -> written to etcd
```

Admission is the last gate before etcd, so a rule here covers every path: `kubectl`, Argo CD, Helm,
an operator, a controller. Two objects make one rule. The **policy** is the rule (what is wrong).
The **binding** says where it applies and what happens on a violation: `Warn` (the client prints a
warning), `Audit` (an annotation on the API server's audit event) or `Deny` (the request is
rejected). Keeping them apart is what lets one rule be tightened for one namespace without editing it.

## Why native policy and not Kyverno (yet)

Kyverno is the better product for the long run, and it is the planned next step. It is the wrong one
for this hardware **today**. It runs four controllers (admission, background, reports, cleanup) and
records every result as `PolicyReport` objects, so it writes steadily to etcd. etcd here sits on a
shared HDD whose WAL fsync already measured about 44 ms and which flapped when Phase 3 started (see
[Parked: Phase 3 observability](roadmap.md#parked-phase-3-observability)). A native policy runs
inside the API server that is already there: no pods, no extra etcd writes, no webhook network hop.
The cost of that choice is described under [Next: Kyverno](#next-kyverno).

## The six policies

| Policy | Flags | Protects against |
|---|---|---|
| `disallow-latest-tag` | an image with no tag, or `:latest`, and no digest | a pod restart becoming a silent upgrade; replicas on different code; rollbacks that cannot work |
| `require-requests-limits` | a container missing CPU or memory, request or limit | scheduler blindness; one runaway pod starving the node (and, on shared disks, the control plane) |
| `disallow-privileged` | `securityContext.privileged: true` | a compromised pod becoming a compromised node |
| `disallow-host-namespaces` | `hostNetwork`, `hostPID`, `hostIPC` set to true (three separate warnings) | reaching node-local services, seeing the node's processes, bypassing NetworkPolicy |
| `disallow-hostpath` | any `hostPath` volume | reading the node's filesystem (kubelet credentials, other pods' secrets) |
| `require-run-as-non-root` | a container that does not end up with `runAsNonRoot: true` (pod-level counts) | root in the container being one bug from root on the node |

Each covers Deployments, StatefulSets, DaemonSets, Jobs, CronJobs and bare Pods, init containers
included. Workloads are checked on CREATE and UPDATE (so editing a violating Deployment warns the
editor); Pods on CREATE only. Pods made by a controller trigger the Pod rule too, but their warning
goes to the controller's log, not your terminal, which is why the workload-level warning is the one
you will see. The manifests under [`platform/admission-policies/`](../platform/admission-policies)
carry the reasoning in comments, one file per policy.

`require-run-as-non-root` is the rule most likely to stay Warn for good. Many popular images assume
root, and fixing one means rebuilding it. It is the to-do list, not a gate.

## Who is exempt

Platform components legitimately break these rules (Longhorn, MetalLB, the Tailscale operator and
node agents use hostPath, host networking and privileged containers), and warning about them daily
would teach everyone to ignore warnings. So every binding skips a named list of namespaces:
`kube-system`, `kube-public`, `kube-node-lease`, `longhorn-system`, `kube-flannel`, `my-keycloak-operator`,
and every namespace in
[`platform/namespaces`](../platform/namespaces) labelled `type: platform`. The list is written once,
as a patch in [`platform/admission-policies/kustomization.yaml`](../platform/admission-policies/kustomization.yaml).

Not exempt, on purpose: `default`, `app-dev/staging/prod`, and namespaces created by hand
(none today: `studyapps` and `databases` were removed on 2026-12-09). That is where findings are wanted.

The list is by **name**, not by label, so an exemption is a visible line in a diff and cannot be
gained by labelling a namespace. It is also a shortcut: `platform` runs only the homepage and
`identity` runs Keycloak and its database, neither of which needs privileges. The honest direction
for the list is to shrink; removing `platform` first is the cheap rehearsal.

## Why Warn and Audit first

- **The blast radius is unknown.** This was written without reading the cluster, so I cannot say
  which existing workloads break which rule. A `Deny` written blind can stop a Deployment from
  replacing a pod after a node failure: the controller's new pod is rejected and the workload quietly
  shrinks. On a cluster whose control plane is already fragile, that is the wrong way to find out.
- **Policies are code and need a test period.** A warning that is wrong costs a moment of attention.
  A denial that is wrong costs an outage, and the person who hits it is usually not the person who
  wrote the rule.
- **Warnings are the to-do list.** The older namespaces will light up. That list, worked down, is
  what makes a later `Deny` safe.

## Seeing violations

**1. In the terminal (Warn).** Applying a violating object prints one line per failed rule, then
succeeds as usual:

```
Warning: Validation failed for ValidatingAdmissionPolicy 'disallow-latest-tag' with binding 'disallow-latest-tag-warn': Images need an explicit tag ... Offending containers: web (nginx:latest)
deployment.apps/web created
```

**2. A sweep of what already exists.** A server-side dry-run update runs the policies against live
objects and stores nothing, so it turns warnings into an inventory. One namespace at a time:

```bash
kubectl -n default get deploy,sts,ds,cronjob -o yaml | kubectl replace --dry-run=server -f -
```

It is a real request to the API server (admission webhooks still see it), so run it while the control
plane is calm, not during a deploy. Pods are not covered (the Pod rule is CREATE only); their
workloads are.

**3. The audit log (Audit).** Each violation becomes an annotation on the audit event, under the key
`validation.policy.admission.k8s.io/validation_failure`. **Check first whether the API server has an
audit policy at all**: kubeadm does not set one by default (look for `--audit-policy-file` in
`/etc/kubernetes/manifests/kube-apiserver.yaml` on a control plane). If it is absent, `Audit` records
nothing and Warn is the only signal. Turning auditing on adds writes to the control-plane disk, so do
not do it casually on this hardware. With a log in place:

```bash
jq -c 'select(.annotations["validation.policy.admission.k8s.io/validation_failure"] != null)
       | {user: .user.username, ns: .objectRef.namespace, name: .objectRef.name,
          v: .annotations["validation.policy.admission.k8s.io/validation_failure"]}' <audit-log-path>
```

**4. Is the policy itself healthy?** After a sync, the API server type-checks every expression and
reports problems in the policy's status. Empty is the expected answer here (see the `dyn()` note
under [Decisions](#decisions-you-can-defend)):

```bash
kubectl get validatingadmissionpolicy -o custom-columns=NAME:.metadata.name,TYPECHECK:.status.typeChecking.expressionWarnings
```

Once Prometheus is back, the API server also exposes a counter,
`apiserver_validating_admission_policy_check_total`, as an alerting hook. I have not checked its
labels against 1.34.

## Putting it on the cluster

Nothing here is automatic. In order:

```bash
./scripts/validate.sh                                    # ALL CHECKS PASSED
# The API server compiles every CEL expression on a dry-run; a bad one is rejected here, stored nowhere.
kubectl kustomize platform/admission-policies | kubectl apply --server-side --dry-run=server -f -
```

Then merge the PR (it creates the Application `admission-policies`, nothing else), open **App Diff**
in Argo CD (expect 12 new objects: 6 policies, 6 bindings) and Sync. The sync is itself safe, because
no binding can reject anything. Then prove the rules work, against the two fixtures in
[`platform/admission-policies/tests/`](../platform/admission-policies/tests):

```bash
kubectl apply --dry-run=server -n default -f platform/admission-policies/tests/compliant.yaml
#   expect: no "Warning:" lines
kubectl apply --dry-run=server -n default -f platform/admission-policies/tests/violating.yaml
#   expect: 8 warnings for EACH of the three objects (the file header lists them)
```

A missing warning for one object means that rule's path for that kind of object is wrong; an
"expression failed" warning means a field-name typo. Both are exactly what this test is for.

## Graduating one policy to Deny, one namespace at a time

Do this per policy and per namespace, never as a sweep, and only when the namespace has been quiet:
no warnings from that policy for at least a week that included a real deploy.

1. **Fix first.** Run the sweep above for the namespace and clear every finding for that policy.
2. **Add a second binding** for that one namespace. The Warn binding stays as it is; the new one
   carries its own selector and is not touched by the exemption patch (it matches only `*-warn`):

   ```yaml
   # platform/admission-policies/disallow-latest-tag-deny-app-prod.yaml  (example)
   apiVersion: admissionregistration.k8s.io/v1
   kind: ValidatingAdmissionPolicyBinding
   metadata:
     name: disallow-latest-tag-deny-app-prod
   spec:
     policyName: disallow-latest-tag
     validationActions: [Deny, Audit]
     matchResources:
       namespaceSelector:
         matchLabels:
           kubernetes.io/metadata.name: app-prod
   ```
3. List the file in `kustomization.yaml`, open a PR, merge, **Sync**, and test with a violating
   Deployment as a server-side dry-run in that namespace (expect a rejection) and a normal deploy
   (expect success).
4. Move on to the next namespace only after a quiet week there too.

Three things to know before you do:

- **The Pod rule can bite at 3 am.** A Deployment that predates the Deny keeps its violating
  template; when a node fails, its replacement pod is rejected and the ReplicaSet just logs
  `FailedCreate`. That is why step 1 comes first.
- **`failurePolicy: Fail` becomes fail-closed.** During Warn it only makes a broken expression
  visible. Once a binding denies, an expression that errors denies too, so a typo becomes an outage
  for that namespace. Do not graduate a policy whose fixture test has ever printed "expression failed".
- **`default` is the last candidate, not the first.** Start where you already control every manifest.

## Rolling back

Rule of thumb: **delete the binding, not the policy.** A policy with no binding does nothing, and a
binding is what gives it effect.

```bash
kubectl delete validatingadmissionpolicybinding disallow-latest-tag-deny-app-prod   # one binding
kubectl delete -k platform/admission-policies                                       # everything here
```

It takes effect within a second or two; nothing restarts. Then record it in git. Prune is off, so
removing a file from git does **not** delete the object, and Argo CD will show the Application
OutOfSync until the object and the file agree: delete the object by hand as above, and remove the
file in a PR. Because the Application is manual, nothing puts a deleted binding back until someone
syncs on purpose.

## Decisions you can defend

- **Native first.** In-process, no pods, no etcd write amplification; see above. The rules map one to
  one onto Kyverno policies later, so the thinking is not thrown away.
- **Policy and binding are separate objects.** The rule says what is wrong; the binding says where
  and how hard. Graduation is a new binding, not an edit to the rule.
- **Exemptions by name, in one place.** One list, one patch, shown in a diff, instead of six copies
  that drift. Failure mode of the patch: a binding not named `*-warn` would match every namespace, but
  with only Warn and Audit that is noisy rather than harmful.
- **`failurePolicy: Fail` while no binding can deny.** An expression that errors is then reported as
  a warning instead of silently never firing, which matters when the CEL could not be run offline. It
  cannot block anything, because blocking needs a `Deny` action that no binding has yet.
- **`dyn(object)` to find the pod spec.** The pod spec sits at a different depth for a Pod, a
  Deployment-like workload and a CronJob. Typing the expression for one kind would make the API server's
  advisory type check complain about the others on every policy. Wrapping `object` in `dyn()` silences
  that, at a price: it can no longer catch a misspelled field. The fixture test pays that price back at
  run time, which is why `status.typeChecking` being empty is expected and says little by itself.
- **Pods on CREATE only.** UPDATE would re-warn the controller on every label or finalizer change.
- **A manual-sync Application.** Same pattern as `argocd-config`, with `ServerSideApply` and
  `ServerSideDiff` so the API server's defaults on these objects are not reported as drift.

## What I could not validate offline

This was written with no cluster access and no CEL engine, so:

- **The CEL has been compiled but never run against a request.** The server-side dry-run of the
  rendered objects (2026-12-05, Kubernetes 1.34) accepted all twelve, which covers syntax, the
  availability of every function used (`matches`, `endsWith`, `join`, `dyn`, `has`), the variable wiring
  and the cost budget. Whether a rule flags the right objects is only learned after a sync, with the
  fixtures under `platform/admission-policies/tests/`.
- **What I did check:** every manifest builds (`scripts/validate.sh`); the rendered objects have six
  policies and six bindings, each binding is `[Warn, Audit]`, carries the exemption selector, and the
  exempt list equals the `type: platform` namespaces plus the six non-repo ones; brackets and quotes
  balance and every variable is defined before use; and the image-tag logic, the only non-trivial
  string handling, gives the intended answer on 19 sample images (checked in Python, whose regex
  agrees with CEL's RE2 for this simple pattern).
- **Field paths** (`spec.template.spec`, `jobTemplate`, `securityContext.runAsNonRoot`, ...) were
  written from the Kubernetes API reference and not machine-checked. Because of `dyn()`, only the
  fixture test will catch a typo.
- **Object schemas** were validated by the same dry-run.
- **Whether Audit records anything** depends on an API server audit policy I could not inspect.
- **Which live workloads trip which rule** is unknown. From the roadmap I expect the older namespaces
  to warn (floating tags, missing limits, root images), but that is an expectation, not a finding.
- **Argo CD's diff** should be clean thanks to `ServerSideDiff`, but I have not seen it.

## Kyverno, alongside the native policies (synced 2026-12-12)

**Status: synced on 2026-12-12 (`platform/kyverno`, Application `kyverno`, manual), in stages: CRDs, then the controller, then the three policies.
All three read `Ready`, and a server-side dry-run of a rule-breaking Pod in `app-dev` drew the two Kyverno warnings, was admitted and got
`seccompProfile: RuntimeDefault`; the same Pod in `default` drew none. Nothing has been measured over time yet (memory, IO).** The gate
written below ("once the disks are SSD") was set aside by a direct request. What changed is not the hardware but the
install: it is the **small** one, built to answer each cost named at the top of this page.

| Cost named above | What `platform/kyverno/values.yaml` does about it |
|---|---|
| Four controllers | **One**: the admission controller. Background, cleanup and reports controllers are off. One replica |
| PolicyReports written to etcd | **No reports** at all (admission, aggregate, background-scan reports off). An Audit result is an Event and the metric `kyverno_policy_results_total` |
| A webhook that can block the API | `forceFailurePolicyIgnore`: **every policy** fails open, whatever it says. Down means "not checked", never "blocked". Read after the sync: five webhooks stay `Fail`, but they match only Kyverno's own kinds (policies, exceptions, global context), so Kyverno down blocks editing a policy, not a workload |

The price of each is the other half of the trade, and it is real: nothing **scans what already exists** (the manual
sweep above is still the only way), there is **no browsable report**, and a dead Kyverno is silent, which is why
`KyvernoAdmissionControllerDown` exists (`platform/kyverno/extras/alerts.yaml`).

**The native policies stay.** The six above run inside the API server, with no pod; none is moved or duplicated. Kyverno
carries what they cannot do, all scoped to `app-dev`, `app-staging`, `app-prod` (nothing runs there yet):

| Policy (`platform/kyverno/extras/policies.yaml`) | Kind | Does |
|---|---|---|
| `require-app-labels` | ValidatingPolicy, Warn + Audit | a pod without `app.kubernetes.io/name` |
| `restrict-image-registry` | ValidatingPolicy, Warn + Audit | an image not from `registry.lab.internal` (built, scanned and signed by the pipeline) |
| `default-seccomp-runtime-default` | MutatingPolicy | fills `seccompProfile: RuntimeDefault` when a pod sets none; a pod that sets its own is untouched |
| `verify-mnmsw-api-spec-qa-attestation` | ImageValidatingPolicy, Deny | production pods require a separately signed QA attestation for the exact image digest |

**Kyverno 1.20 no longer runs the old `ClusterPolicy` kind**, so these are the new CEL-based `policies.kyverno.io` types,
the same expression language as the native policies. **Image signatures:** `verify-mnmsw-api-spec-signature`
(ImageValidatingPolicy, Deny) refuses an application pod whose `registry.lab.internal/mnmsw-api-spec` image has no Cosign
signature from the pipeline's key. Two things it needs that are easy to miss: Kyverno must trust the private CA to read the
signature from the registry (the `lab-ca` ConfigMap, mounted in `platform/kyverno/values.yaml`), and the attestor sets
`ctlog.insecureIgnoreTlog`, because the pipeline signs without the public transparency log. Missing either, every rollout
is denied (seen on 2026-12-19).

Production also requires the `qa-passed` in-toto attestation, signed with the separate
`qa-cosign-key`; dev and staging deliberately require only the build signature so QA can
be performed before production admission.

**Not checked:** that the CEL in the four policies compiles (Kyverno compiles it when the policy is admitted; a mistake
shows as `Ready: False`, so the policies sync last and the status is read straight away), that the generated webhook
configurations are all `Ignore`, the memory of the pod, and what it costs the API server per request.

### The original plan, for the record

Move to Kyverno once the control-plane disks are on SSD or NVMe, the same gate as un-parking Phase 3
(see the roadmap). It adds what native policy cannot do: **background scans** of resources that
already exist (VAP only sees requests, hence the manual sweep above), **PolicyReports** and a
browsable record, **mutation** (inject default limits or a `securityContext`), **generation** (a
default NetworkPolicy per namespace), image signature verification and per-resource exceptions that
are easier to review than a namespace list. Keep the native policies until Kyverno has matched them
in Audit for a while; the two can run side by side.
