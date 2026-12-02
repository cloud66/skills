# Importing a running Kubernetes application into Cloud 66

You bring a running application under Cloud 66 management without changing what runs. Cloud 66
stores the user's manifests as templates (ytt, https://carvel.dev/ytt/), renders them, and applies
them with kubectl. The application is born in dry-run mode, and every deployment you create on an
external cluster is a dry run regardless: you loop until the deployment's diff holds only changes
the user expects, then the user flips it live and deploys from the Cloud 66 UI. Cloud 66 never
edits the user's files; you do.

The application must already run in the target namespace; every step compares against live state.
If the namespace is empty or the manifests were never applied, this workflow does not apply: tell
the user that deploying manifests that run nowhere yet to their own cluster is not supported
through the agent yet, and that once they apply the manifests themselves you can import the
running application. Do not run this loop.

## How Cloud 66 treats the manifests

Read this before touching a file. The classic mistake is assuming Cloud 66 overrides values on its
own. It does not.

- A file with no ytt expression (`#@ ...` or `(@= ... @)`) is applied exactly as written. Cloud 66
  adds only its `cloud66.com/catalog` and `cloud66.com/source` annotations and labels, on the
  object and on pod templates.
- `cloud66.com/service: <uid>` in a file's top-level `metadata.annotations` links that file to a
  Cloud 66 service and exposes `cloud66.service.*` to it. That is all it does: a value reaches the
  cluster only where the file says `#@ cloud66.service.image` (or `.replicas`, ...). Cloud 66
  reads the link only from the file's top-level metadata; the same key under
  `spec.template.metadata.annotations` binds nothing.
- Bulk import replaces ALL templates, one template per YAML document (a `---` inside a `#@ if` or
  `#@ for` block does not split). It works only while the application is in dry-run mode and no
  GitHub template sync is connected. A file dropped from the folder means Cloud 66 stops managing
  its resources; nothing is deleted from an external cluster.
- A dry run builds git-sourced services, so `source_type: git` works inside the loop. The build
  lands in Cloud 66's registry: the workload needs `imagePullSecrets` and a Secret template
  rendering `cloud66.app.buildgridImagePullCredentials` (example on the values page, section 3).

## 1. Manifests

The import reads every `*.yml`/`*.yaml` under one folder, delivered either as a tarball you upload
(no repository access needed) or from a git repository Cloud 66 can clone: the account SSH key
granted read access, as for any application repository. One folder per application, holding one
namespace.

Source, in order of preference:

1. The manifests the user already applies.
2. Otherwise the user exports from the cluster: ask which kubeconfig file to use (its path, never
   its contents), then they run
   [`scripts/export-k8s-manifests.sh <kubeconfig> <out>`](../scripts/export-k8s-manifests.sh)
   (needs kubectl and yq v4) and hand you the one `<out>/<namespace>/` folder. Clean it before you
   import it, as below.

Cleaning an export: the script writes out every object as the cluster returns it, except Secrets and
Helm's release records, which contain them. Much of that does not belong in a template, and which
parts depends on the cluster's Kubernetes version and on what is installed in it. Work it out from
the files themselves: the examples below are not the full list. Copy the folder and clean the copy;
the export stays untouched. A template holds what a person would write to create the object. Remove
everything else:

1. Objects the cluster makes and keeps up by itself. Files are named `<type>-<name>.yaml`, so list
   the file names first and drop whole types before you read anything: Events, Leases, pod metrics.
   Then drop single objects: those with `metadata.ownerReferences` (a Deployment's ReplicaSets and
   Pods, a CronJob's Jobs, EndpointSlices; the owner makes them again), the Endpoints of a Service
   that has a selector, and those every namespace is given, such as the `kube-root-ca.crt`
   ConfigMap. A Pod or Job that nothing owns was written by someone: keep it.
2. Fields the API server or a controller fills in, in every object you keep: `status`; `uid`,
   `resourceVersion`, `generation`, `creationTimestamp` and the like in `metadata`; bookkeeping
   annotations such as `kubectl.kubernetes.io/last-applied-configuration` and
   `deployment.kubernetes.io/revision`; values the cluster assigned, such as a Service's `clusterIP`
   (`clusterIP: None` was written by someone).

When you cannot tell whether something was written or filled in, keep it: the dry run shows what the
cluster refuses, while a field you removed by mistake may not show in the diff at all.

Checklist for any source:

- nothing that the cluster makes or fills in (see cleaning an export)
- no cluster-scoped resources (CRDs, ClusterRoles, StorageClasses). A Namespace manifest is optional;
  if kept, its name must be the application's namespace
- no Secret manifests: base64 is not encryption. Secrets stay in the cluster, unmanaged, and
  workloads keep referencing them
- `metadata.namespace` on every namespaced resource (kubectl applies without `-n`): the
  application's namespace literally or as `#@ cloud66.app.namespace`. The import rejects a
  missing namespace, another namespace, and any other expression

If the user wants Cloud 66 to render their Secrets, tell them what it takes: they add each value in
the Cloud 66 UI, on the application's Settings → Variables → Secrets page (never in chat), and a
Secret template renders them from `cloud66.app.secrets`. The values page (section 3) shows that
template.

## 2. Cluster and application

You pick the names of the application and, if it is new, the cluster. Propose them to the user in
one message and wait for their answer before creating either; they may want different ones.

If the cluster is new, tell the user in that same message that Cloud 66 installs kvent on it. This
is not optional, so do not ask whether to install it: `create_external_csv3_cluster` refuses anything
but `kvent_installation_requested: true`. Tell them what it means for their cluster:

- what it gives: the dashboard shows each application's pods and their status, job runs, and the
  cluster's storage classes;
- what it installs: a 3-replica Deployment in its own namespace (`c66-cluster-kvent-…`), with a
  cluster-wide role that can read every resource type (it never watches Secrets), reporting to
  Cloud 66;
- what the cluster must allow: kvent's pods connect out to Cloud 66 (the address is in
  `create_external_csv3_cluster`'s description). Where they can't, kvent never reports, and the
  dashboard shows "Not reporting" instead of pod counts;
- when: the first real deploy installs it, and until then every dry run lists it as new. If the
  cluster refuses it, deploys fail until that is fixed on the cluster. A dry run shows a refusal of
  the namespace or of the cluster-wide role; a refusal of anything inside kvent's namespace (its
  Deployment, Secret, ServiceAccount, Role and RoleBinding) only shows at the first real deploy,
  because that namespace does not exist before that.

If the user does not want kvent, tell them the cluster cannot be added without it, and do not
create it.

- `list_clusters`; if the cluster is not there, `create_external_csv3_cluster`. It is registered
  without credentials. Give the user the returned `kubeconfig_url` ("Open this link to connect the
  cluster: <url>. Tell me when it's done."): that page takes the kubeconfig and explains what it
  needs (static token or client certificate; exec plugins such as gke-gcloud-auth-plugin are
  rejected). Do not describe a path through the dashboard instead. When the work is waiting on
  the kubeconfig, put this request last in the message, after any summary or notes, so the link
  is the last thing the user reads. Never ask for it in chat. If
  the link is lost, `get_cluster` returns it again while the cluster has no kubeconfig. The import
  can proceed meanwhile; the first dry run needs `get_cluster` to report `has_kubeconfig: true`.
- Namespace: read it from the manifests, ask if unclear. `create_csv3_application_on_external_cluster`
  with it.

## 3. Services and templating

For each workload the user wants to control from Cloud 66 (image, replicas, later builds):

1. `create_csv3_service` mirroring what runs: `source_type: image` with the running image, or
   `source_type: git` with repository, branch and Dockerfile when the user wants Cloud 66 to build
   it; `desired_count` = live replicas, the container `command`, `kubernetes_kind`, ports = the
   container ports (`tcp`, no `external_port`; on a bring-your-own cluster ports describe, they do
   not expose). Any field that differs from live becomes a diff hunk in the loop.
2. Take `uid` from the `create_csv3_service` result and add `cloud66.com/service: <uid>` to the
   workload's top-level `metadata.annotations`, then replace exactly the fields Cloud 66 should
   control with ytt expressions. The minimum for "change the image from the dashboard":

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: shop
  annotations:
    cloud66.com/service: service-5f2c8a1e9b3d4c7f8a6e0b1d2c3f4a5b
spec:
  replicas: #@ cloud66.service.replicas
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
      annotations:
        cloud66.com/restart-trigger: #@ cloud66.service.restartTrigger
    spec:
      containers:
      - name: web
        image: #@ cloud66.service.image
```

The `restart-trigger` line is how Restart Service in the dashboard works. A linked workload without
it never restarts from the dashboard, and a Secret or ConfigMap change alone restarts nothing, so
add it to every linked workload.

The values page lists every supported value, with examples:
https://help.cloud66.com/deploy/3/build-and-config/csv3-template-values. Read it before you template
a file and use only the values listed there; Cloud 66's own generated templates reference others,
which are internal and can change.
Workloads the user does not want to control from Cloud 66 need no service and no annotation;
Cloud 66 still imports their files and applies them to the cluster unchanged on every deployment.

## 4. The loop

At most 10 rounds; then hand the user the residual diff with your judgement.

1. Deliver the manifests folder:
   - upload: `create_template_upload(account_id, application_id)` returns `upload_url` and
     `upload_id`. Then, from the folder's parent:
     `tar czf templates.tgz -C <folder> . && curl -fsS -T templates.tgz '<upload_url>'`
     (curl prints the sha256 the server received). Then
     `bulk_import_templates(account_id, application_id, upload_id, sha256)` with the sha256 from
     `shasum -a 256 templates.tgz`. The url takes one upload and expires after an hour: mint a
     new one every round.
   - git: commit and push, then `bulk_import_templates(git_repo, git_reference, git_subdirectory)`
     with the commit SHA as `git_reference`.
2. Poll `get_operation` until `status` is `success` or `failed`. Check: `error` is empty and, in
   `bulk_template_import`, created + updated + unchanged equals your document count. Errors name
   the offending file, namespace or reference. `git_hash` there is the commit SHA or the
   tarball's sha256.
3. Deploy: call `list_csv3_services` first, then `apply_csv3_service_changes` when any service
   shows `has_unapplied_changes: true` (on an external cluster, creating or changing a service
   always sets it), otherwise `create_deployment`, which leaves unapplied services out. Apply is
   one call for the whole application: it applies every staged service change and queues the
   deployment itself, so its operation id is the deployment id below. That deployment renders the
   files linked to the applied services and those linked to none; if you also changed a file linked
   to another service, follow it with `create_deployment` and judge that deployment instead. Poll
   `get_deployment` until `status` is `success` or `failed` (on failure read `get_deployment_logs`).
4. `get_deployment_diff` with the deployment id. Judge every entry with section 5.
5. Unintended or destructive entries: fix the file for template problems and the service for value
   problems (`update_csv3_service`, once per service), then back to 1, or straight to 3 when you
   changed no file. If a fix drops a file from the folder, tell the user: Cloud 66 stops managing
   its resources. Only expected and intended entries: section 6.

Poll with exponential backoff and full jitter: minimum 10s, maximum 60s. Give the user the logs URL
from the deployment result.

## 5. Judging the diff

| Verdict | What it looks like |
|---|---|
| expected | `+ cloud66.com/catalog: ...` and `+ cloud66.com/source: cloud66` lines, as annotations and labels, on the object and in `spec.template.metadata`; `+ cloud66.com/restart-trigger: <timestamp>` in `spec.template.metadata.annotations` where the file renders it; `last-applied-configuration` rewritten |
| intended | a value you changed this round on purpose, including the image of a git-sourced service |
| unintended | any other value change. Traceable to a `#@` expression: the service spec differs from live, fix the service. Not traceable to one or to the stamps: drift. Cloud 66 renders only the imported files, so the live definition has moved on from git; report it, say that a real deploy puts the live value back to what git says, and let the user decide which side is right. A general go-ahead such as "fix whatever needs fixing" does not decide it: ask which side is right for each drifted value, and change neither side until they answer. Then change only that value: anything that already matches live stays as it is. Do not theorise about Cloud 66 internals |
| destructive | apply errors (`field is immutable`, admission rejections); replicas to 0; removed ConfigMap or Secret keys; Ingress host or path changes; PVC or StorageClass changes; RBAC widening |

- `templates_removed` lists resources Cloud 66 deployed before whose template has since
  disappeared. When it is not empty, tell the user what that means: nothing is deleted from the
  cluster; a real deploy only stops tracking them. Then confirm the disappearance was intended.
- The diff also lists Cloud 66's own kvent resources: everything in the `c66-cluster-kvent-…`
  namespace, and the ClusterRole and ClusterRoleBinding named `kvent-observer-…`. They are expected,
  and new until the first real deploy. An error on one of them fails the dry run and means the
  cluster refuses kvent (usually permissions): tell the user what the message says. They fix it on
  the cluster; nothing in the manifests does. A clean dry run does not prove the cluster will accept
  what goes inside kvent's namespace: say so when you present the diff.
- Render errors: `struct has no .service field or method` is `cloud66.service` in a file without
  the link annotation: add the annotation if the file belongs to that service, otherwise replace the
  value with a literal or a `cloud66.app` value; `cannot set non-string value` is a number inside
  `(@= ... @)` (wrap it in `str()`); anything else is usually ytt syntax. Apply errors: kubectl
  server-side validation; read the message.
- Where a file renders `cloud66.service.commands` and `args`, the command's first word lands in
  `command` and the rest in `args`. Same argv as before: expected, not drift.
- Every time you present a diff, say that the first real deploy restarts each workload once
  because of the pod-template stamps.

## 6. Ready to deploy

The loop ends when the diff holds only expected and intended entries. Tell the user, in this order:

1. one plain sentence: the application is imported and its dry run is clean, with no unexpected
   changes. Leave Cloud 66 internals (stamps, catalog annotations, service links) to the table;
2. the judgement table. Drop the verdict column when every row is expected;
3. that the first time they apply changes, each workload restarts once, naming them;
4. where the imported templates and the untouched export are on disk;
5. anything only you know that must be settled first, such as another Cloud 66 application still
   managing the same namespace, as a paragraph headed **Before you apply changes:**. End it with an
   action the user can take ("Stop deploying `<other app>` before you apply changes from
   `<name>`"), never a decision with nothing to do. Do not suggest deleting the other application;
6. last, a link to the application's home page: `get_application` returns `url`. Write exactly:
   "To apply your changes, [open the <name> application](<url>) and follow the steps under
   **Review your imported application**." That page covers reviewing the diff, turning off dry-run
   and deploying, so do not restate those steps or link the settings page yourself.

Say "apply your changes", as the page does, not "go live": the application already runs.

Your work ends there, even if the user asks you to apply the changes: advise, do not deploy, and
offer nothing for after the deployment. If the user says dry-run is off, remind them to deploy from
the application's home page; make no further call and offer nothing more.

## Never

- Run this loop against a namespace where nothing runs, however small the difference seems.
- Ask for a kubeconfig's contents or a secret value in chat.
- Run kubectl against the user's cluster; the user runs exports and reconciles drift themselves.
- Edit or remove `cloud66.com/<kind>: <uid>` annotations the user added themselves.
- Suggest disabling dry-run before the diff is clean, or look for a tool that does it.
- Look for a tool or flag that deploys for real on an external cluster, or tell the user one exists.
- Report done while the diff has errors, unexplained `templates_removed` entries, or unintended hunks.
