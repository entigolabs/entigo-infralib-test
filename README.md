# entigo-infralib-test

Test and release framework for repositories of [Entigo Infralib](https://github.com/entigolabs/entigo-infralib) modules: the OpenTofu modules and Helm charts the [agent](https://github.com/entigolabs/entigo-infralib-agent) provisions a platform from.

A module repository keeps its tests as ordinary Go tests next to each module. This repository provides

- the Go packages those tests import (`env`, `tf`, `k8s`, `aws`, `google`, `oracle`, `azure`, `retry`, `random`, `logger`),
- `infralib-test`, the command that turns the agent configurations under `environments/` into runnable ones and runs the module tests with readable output,
- per-cloud container images `entigolabs/entigo-infralib-test-{aws,google,oracle,azure}` that hold the agent, the cloud tooling, a Go toolchain and warmed caches, the `entigolabs/entigo-infralib-test-kubectl` image that runs the agent's Kubernetes steps and their module tests on every cloud without any cloud tooling, plus the small `entigolabs/entigo-infralib-test-cli` image with the command and the scripts that a module repository bootstraps from,
- a host orchestrator (`scripts/infralib-test.sh`) that runs the agent and the tests from those images with nothing but bash and docker on the host,
- reusable GitHub workflows a module repository calls.

[entigo-infralib-example-source](https://github.com/entigolabs/entigo-infralib-example-source) is the smallest complete consumer and the place to start.

## Status

In use: the example repository runs its pull request, main, stable and release workflows on AWS, Google Cloud and Oracle from this framework, and entigo-infralib's own tests are moving over. See [Roadmap](#roadmap).

## How a module repository is laid out

```
environments/<cloud>_<prefix>.yaml   one agent configuration per environment
go.mod                               requires github.com/entigolabs/entigo-infralib-test
test.sh                              copy of templates/test.sh, pins the framework version
modules/<type>/<name>/               a module: aws/vpc, aws-v2/route53, google/gke, k8s/argocd ...
modules/<type>/<name>/test.sh        copy of templates/module-test.sh: tests this module from its directory
modules/<type>/<name>/test/
    <env>.yaml                       agent inputs of the module in that environment (optional)
    *_test.go                        the module's tests
    module.yaml                      optional settings of the module's tests, see below
```

### environments/

Each file is an ordinary [entigo-infralib-agent](https://github.com/entigolabs/entigo-infralib-agent) `config.yaml`. The file name carries what the agent takes from its flags: `aws_biz.yaml` is cloud `aws`, prefix `biz`. The framework adds nothing to the format. Before a run it patches a copy:

- the repository itself becomes the first source, restricted with `include:` to the modules it holds, so the agent takes everything else from the file's own `sources:`;
- modules without a `name` get the agent's conventional one, `<module>` for terraform modules and `<module>-<prefix>` for k8s modules;
- modules of this repository get the inputs of their `test/<env>.yaml`;
- in a pull request, the modules under test are appended as steps of their own, each marked `default_module`, and so is the first of the gateway copies the steps carry: the config then holds those modules twice, and the agent's config-wide typed lookup (`tmodule`) fails on a type it finds several times with no default, as when two modules under test refer to each other, while its config validation rejects two defaults of a type; a source the environment marks `default_module` itself is not marked again;
- `manual_approve_run` and `manual_approve_update` default to `never`, because a test run has nobody to answer the agent's prompt; a step that sets them keeps its value.

Everything else passes through untouched, so a new agent field needs no framework change.

Two optional companions let an environment differ from the executor's defaults while the yaml stays a plain agent configuration:

- `environments/<env>.env`, `KEY=VALUE` lines in docker's `--env-file` format (blank lines and `#` comments skipped, values taken as written). Its variables override the executor's for that environment only: in its agent container, in its tests (`e.Getenv`, and `e.Region` and friends are read through it) and in the kubeconfig action. `AWS_REGION=us-east-1` puts one environment in another region, `OCI_KUBE_ENDPOINT=PRIVATE_ENDPOINT` changes how one agent reaches its cluster. The file is committed, so nothing secret goes in it.
- `environments/ca-certificates/*.crt` for every environment and `environments/<env>/ca-certificates/*.crt` for one (a file of the environment's own replaces a shared one of the same name). The generator copies them to `agents/<env>/ca-certificates/`, which the agent hands to every step and the base images install into their trust store, so the agent's `argocd` CLI accepts a gateway certificate from a private CA or from Let's Encrypt staging. The route probe mounts the same files and appends them to curl's bundle, so the day its `-k` goes, it trusts what the agent trusts.
- `environments/config/<step>/include/*` for every environment and `environments/<env>/config/<step>/include/*` for one (same precedence). These are the agent's step include files: it copies them into the step's working directory, so an extra `.tf` file joins the step's root module and can reference the step's modules (`module.dns.int_zone_id`, `module.main.vpc_id`), the way a hand-written agent configuration keeps them in `config/<step>/include/` next to `config.yaml`. The generator copies them to `agents/<env>/config/<step>/include/`, where the agent reads them. A file for a step the environment does not have is an error.

```yaml
sources:
  - url: oci://public.ecr.aws/entigolabs/entigo-infralib-release
steps:
  - name: net
    type: terraform
    modules:
      - name: vpc                       # not in this repository: comes from the sources above
        source: aws/vpc
        inputs:
          vpc_cidr: "10.0.0.0/16"
      - source: aws-v2/route53
      - source: aws/hello-world         # of this repository: inputs from modules/aws/hello-world/test/aws_biz.yaml
  - name: infra
    type: terraform
    vpc: {attach: true}
    modules:
      - source: aws/eks
  - name: apps
    type: argocd-apps
    argocd_namespace: argocd-biz
    modules:
      - source: argocd                  # name defaults to argocd-biz
      - source: aws-alb
      - source: hello-world
```

A module of this repository is part of an environment when a step lists it. Its `test/<env>.yaml` holds only what that scenario changes: never restate a default, or a changed default goes unnoticed by the tests and reaches a release. An empty input file (comments only) is the normal case for a module tested with its defaults. A module the repository does not contain is external: the agent fetches it from the first of `sources:` that provides it. That is how a repository with one chart gets a whole platform to test it on.

What the agent reads from its environment, the framework reads from the same place: `AWS_REGION`; `GOOGLE_PROJECT`, `GOOGLE_REGION`, `GOOGLE_ZONE`; `OCI_REGION`, `OCI_COMPARTMENT_ID`; `AZURE_LOCATION`, `AZURE_SUBSCRIPTION_ID`, each overridable per environment by `environments/<env>.env`. Nothing is defaulted. The cluster to connect to is the environment's `aws/eks`, `google/gke`, `oracle/oke` or `azure/aks` module, named `<prefix>-<step>-<module>` by the agent. `k8s.Connect` finds the context the cloud CLI created for it in the executor's kubeconfig (`aws eks update-kubeconfig` names it after the cluster ARN, `gcloud container clusters get-credentials` as `gke_<project>_<location>_<name>`, `oci ce cluster create-kubeconfig` as `context-<name>-<OCID suffix>`, `az aks get-credentials` after the cluster itself); an Oracle test also imports the `oracle` package, whose resolver covers the OCID-only context names of older oci CLIs from the cluster id output. A route check reads the HTTPRoute and its Gateway, so no gateway or DNS configuration is needed.

### test/module.yaml

Optional, one file per module, read with strict keys. It holds what the framework needs to know about a module beyond its inputs:

```yaml
pin_step: true
kube_score_ignore: [pod-networkpolicy]   # the vendored upstream chart ships no NetworkPolicy
run_days: tue                            # costly to keep installed: only on Tuesdays, and in its own pull requests
```

`kube_score_ignore` lists kube-score checks the static check of a chart skips on top of the framework's defaults, by check id, for what an upstream part of the chart fails by design; say why in a comment. See Running below.

`pin_step` is for modules that cannot be installed twice on one environment, or whose second installation would hide whether the branch's one works: external-dns, argocd, a gateway controller, an aws-alb, a karpenter. A pull request normally tests a module in a per-branch step under a branch-prefixed name next to the regular installation. A pinned module keeps its regular name instead, so the pull request replaces the shared installation for its test, and the installation keeps that version until the module itself is merged, or the next stable or release run puts everything back to its release. A pinned k8s module still runs in a step of its own, so nothing else of its regular step is applied. A pinned terraform module runs inside its regular step together with the other modules of that step.

`run_days` is for a module that costs money for as long as it is installed and that nothing else refers to (an AWS Config recorder, say). It is the day-of-week field of a cron expression, in UTC: a day (`tue`, `tuesday`, `2`; `0` and `7` are both Sunday), a range (`mon-fri`), a list (`mon,thu`), `*`, or `never`. A run that is not about the module itself — stable, release, a main run that changed no module, a local run without module arguments — includes the module only on those days: on the others the generator leaves it out of its step in `agents/<env>/config.yaml` and its tests are not run, and both say so in the log. A run that names the module always includes it: its pull request, the main run after its merge, `./test.sh run modules/aws/config-rules`. So with `never` the module is installed and tested only when somebody works on it, and with a day it is also checked once a week against whatever changed around it. Leaving the module out of a step that is applied removes an installation an earlier run left there. Three things to know: the environment still lists the module, so its `test/<env>.yaml` and its tests stay as they are; a module with `run_days` cannot be the only module of its step, and another module's inputs must not refer to it, since on most days it is not in the configuration; and a release made on another day has not tested it. The day is the run's: `test.sh` fixes it once as `INFRALIB_RUN_DATE` (today in UTC unless set) for the agent configuration and the tests alike, the workflows fix it once per job, and `INFRALIB_RUN_DATE=2026-11-24 ./test.sh run` runs as if it were that day.

A module's pull request job waits only for the older runs it can collide with. Runs of its own branch share their per-branch steps, so it waits for those. A pinned k8s module is applied to the shared installation in a step of its own, so its job also waits for older runs that test the same module on any other branch, and for nothing else: pull requests of different modules run alongside each other. A pinned terraform module is applied inside its regular step with the step's other modules, so it waits for every older run of the workflow. The main workflow is a separate workflow and is not part of that queue.

### Writing a module test

A module test runs once per environment the module is part of, as parallel subtests named after the environment. A module can have as many test functions as it needs; each one decides whether it is the same everywhere (`env.Run`) or differs per environment (`env.RunEach`).

```go
package test

import (
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/entigolabs/entigo-infralib-test/env"
	"github.com/entigolabs/entigo-infralib-test/k8s"
)

// Same expectation everywhere.
func TestDeployment(t *testing.T) {
	env.Run(t, func(t *testing.T, e *env.Environment) {
		c := k8s.Connect(t, e)                                          // the environment's cluster, in the module's namespace
		k8s.WaitUntilDeploymentAvailable(t, c, c.Namespace, 60, 6*time.Second)
	})
}

// Distinct expectations per environment. The map must cover exactly the
// environments the module is part of; a gap either way fails the run.
func TestRoute(t *testing.T) {
	env.RunEach(t, map[string]env.TestFunc{
		"aws_biz": testRoutePublic,
		"aws_pri": testRouteAbsent,
	})
}

func testRoutePublic(t *testing.T, e *env.Environment) {
	c := k8s.Connect(t, e)
	// Hostname, scheme, port and the load balancer address all come from the
	// HTTPRoute and its Gateway; the check runs an in-cluster curl Job pinned
	// to the address with the Host header set, so internal load balancers
	// work and DNS propagation does not matter. 200 at / is the default.
	route := k8s.WaitUntilRouteReachable(t, c, c.Namespace, 100, 6*time.Second)
	require.False(t, route.Internal(), "%s must be public", route.URL())
}

func testRouteAbsent(t *testing.T, e *env.Environment) { /* assert no HTTPRoute exists */ }
```

A terraform module test reads its step's OpenTofu outputs with `tf.Get(t, e)`, which needs the cloud package imported for its output reader (`import _ "github.com/entigolabs/entigo-infralib-test/aws"`); k8s tests need no cloud package. A route check names the HTTPRoute to probe, or passes `""` for the namespace's only one. A test that talks to a workload without a route uses `k8s.PortForwardService(t, c, service, port)`, which forwards a local port to a pod of the Service the way `kubectl port-forward` does.

Tests never hold cloud account ids, cluster names or hostnames: the cluster is derived from the environment's cluster module, routes and gateways are read from the cluster. Where a module was applied comes from the generated agent config (`env.ModulePlacement`), so the same test works in a regular step and in a per-branch step. Credentials and the kubeconfig are the executor's; the framework only picks the context. A test that needs credentials beyond the cloud's own, a second IAM user to try a role with, say, reads them from variables the executor names in `INFRALIB_TEST_EXTRA_ENV` (space or comma separated), which the orchestrator passes into the test containers; the committed `environments/<env>.env` files are no place for them.

**Running against one environment.** `./test.sh test --env aws_biz` (or `INFRALIB_ENVIRONMENTS=aws_biz` for a bare `go test`) selects the environments; `env.Run` and `env.RunEach` run only those and skip the test when none is selected. Subtests are named after the environment, so `go test -run 'TestRoute/aws_biz'` works as well.

Parallelism, from the outside in: the orchestrator runs the agent for every environment at once, then the tests for every cloud at once, one container per cloud image (its lines prefixed with the cloud when there are several, as the agents' are with their environment); inside a container `infralib-test run` lets `go test` run several modules' test packages at once (`-parallel`, default 8, passed as `go test -p`) and several parallel subtests at once within a package (`-parallel-tests`, default 32, passed as `go test -parallel`, whose own default is the runner's core count): the tests mostly wait on the cloud, so both are more than the runner has cores; within a module, `env.Run` and `env.RunEach` run the environments of that cloud as parallel subtests.

## Running

```
./test.sh                              provision every environment you have credentials for, then test every module
./test.sh modules/k8s/hello-world      test one module in a step of its own on the shared environments
modules/k8s/hello-world/test.sh        the same, from the module's directory (templates/module-test.sh)
./test.sh --env aws_biz test           only the tests, environments already provisioned
./test.sh --destroy modules/aws/foo    tear the per-module step down afterwards
./test.sh static modules/k8s/hello-world  static checks only, no cloud: tflint, or helm lint + helm template + kube-score
./test.sh vendor modules/aws/efs       vendor the community OpenTofu modules of the module's vendor.yaml; --check verifies them
./test.sh envs [modules...] | generate | agent | shell ENV [-- command]
./test.sh --help
```

`static` needs no credentials: a terraform module is linted with tflint (the `terraform_required_providers` rule is off, since the agent generates the providers) after its vendored community modules, if it has any, are verified (see below), a chart gets `helm lint --strict`, a `helm template` render and a kube-score of the result, with the chart's `values-images.yaml` (the image digests the agent adds as a value file) and `test/static_values.yaml` when it has them (a `values-images.yaml` may only add digests: the render with it must equal the render without it once every `@sha256:<digest>` it added is taken off, by default and with each `values-<cloud>.yaml` that renders without agent inputs, so an entry a version bump left behind fails the check; lines a chart generates anew on every render, such as secrets, are not compared) and the kube-score checks of `test/module.yaml`'s `kube_score_ignore` skipped on top of the defaults every platform chart fails by design (pull policy, read-only root filesystem, user ids, pod disruption budgets, statefulset service names, identical liveness and readiness probes). The tools run as pinned containers (`scripts/static.sh`). The pull request workflow runs the same checks for every changed module, in parallel with the tests.

### Vendored community modules

A terraform module that calls a community module from the registry makes `tofu init` download it from GitHub, even when the module itself came from an OCI package in a private registry. `./test.sh vendor <module-dir>...` (`scripts/vendor.sh`) puts the community modules into the module instead, laid out like a chart's dependencies (`Chart.yaml`, `Chart.lock`, `charts/`):

| File | Written by | Content |
|---|---|---|
| `vendor.yaml` | hand, or update automation | what is wanted: a registry `source` (`<namespace>/<name>/<provider>`, without a `//submodule` path) and a `version` per module |
| `vendor.lock` | `test.sh vendor` | what that resolved to: the directory `name` under `vendors/` (the name of the module's git repository), the repository, the commit and a checksum of the vendored tree; also, marked `required_by`, the modules those call, which the script discovers by itself |
| `vendors/<name>/` | `test.sh vendor` | the module at that commit, without its examples, tests, docs and build files; every `README.md` and the licence file are kept |

```yaml
# modules/aws/efs/vendor.yaml
modules:
  - source: terraform-aws-modules/efs/aws
    version: 2.2.1
```

The module calls it with `source = "./vendors/terraform-aws-efs"` (or `"./vendors/<name>/modules/<sub>"` for a submodule) and no `version`. A version bump is an edit of `vendor.yaml` and another `./test.sh vendor <module-dir>`; never edit `vendor.lock` or the directories by hand. `./test.sh vendor --check [<module-dir>...]` verifies offline that the lock is what `vendor.yaml` asks for and that every vendored tree matches its checksum; the static checks run it for every module with vendored modules, the update report reads the versions from `vendor.yaml`, and the SBOM of the module's OCI package lists the vendored modules from `vendor.lock`. Mark the directories as generated in `.gitattributes` (`modules/*/*/vendors/** linguist-generated=true`) so that they collapse in diffs while `vendor.yaml` and `vendor.lock` stay visible.

A vendored module that calls a registry module of its own (terraform-aws-eks and its kms module, say) gets that module vendored too, without a `vendor.yaml` entry: the script discovers the call and vendors the module next to its caller, in a directory named after both (`vendors/terraform-aws-eks--terraform-aws-kms`), in the highest version the call's constraint allows, and rewrites the call to that path. `vendor.lock` lists it like any other module, marked `required_by: terraform-aws-eks`. The prefix keeps two modules that require different versions of the same module apart, and the version follows the caller: it changes when a new version of the caller asks for another one, never on its own, and the update report does not list it. Only the calls that can be reached from what the module uses are followed (the root or the submodules the module's own calls name), so a submodule nobody calls keeps its registry calls, which OpenTofu never loads. Those rewritten call lines are the only difference between a vendored tree and its upstream commit. `--check` also fails when a module with a `vendor.yaml` can still reach a module call that is downloaded at init time, in its own files or in a vendored module. Vendor after writing the module's calls: with no call to go by, the module's root is assumed. The script needs curl, git and sha256sum on the host.

`test.sh` is a 20-line bootstrap committed in the module repository (`templates/test.sh`), and `modules/<type>/<name>/test.sh` a 7-line hand-over to it (`templates/module-test.sh`). Neither knows anything about clouds or environments: the bootstrap pins `INFRALIB_TEST_VERSION`, extracts `scripts/` from the `entigo-infralib-test-cli` image of that version into the git-ignored `.infralib-test/` and runs the orchestrator, which

1. reads the environments and their clouds through `infralib-test envs` in the cli image,
2. selects the environments: the ones given with `--env`, otherwise every environment whose cloud has credentials and region settings in the shell,
3. writes `agents/<env>/config.yaml` with `infralib-test generate`,
4. runs `ei-agent run --pipeline-type=local` once per environment in parallel from the per-cloud image, with the checkout mounted at `/conf` as the repository's own source,
5. runs `infralib-test run` once per cloud, all at the same time, which executes `go test -json` for the selected modules and prints a line when a test starts and one when it finishes, a failed test's full output, and a summary; full logs go to `logs/<cloud>/`.

With module arguments each module is applied in a step named `<step-prefix>-<module>` (prefix from user and branch, `main` on the main branch in CI), a k8s module under a branch-prefixed application name, so a branch never touches the shared installation. The prefix is four characters of the user and seven of the branch, so two branches whose names share their first seven characters share a step; name branches apart in their first word. `--in-place` applies the modules under their regular names instead, the post-merge use: a k8s module still gets a step of its own, named the same way, so that the other modules of its regular step are left as they are; a terraform module runs inside its regular step, together with the other modules of that step, since a second step would be a second state. The regular steps stay in the generated config in both cases, unapplied, so every template reference resolves. `test/module.yaml` with `pin_step: true` makes a module behave in place in pull requests too.

The agent runs from the test image itself, so agent, tofu, kubectl and the tests always come from one image. `INFRALIB_AGENT_IMAGE` overrides that for pre-release agents.

### Running from another account, and from GitLab

`ROLE_ARN` names a role in the account the environments live in, assumed for everything the orchestrator runs there: the agent, the tests, the kubeconfig, the nuke and the publish. The credentials to assume it with are the shell's own: a pod's web identity (`AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE`, IRSA on EKS), access keys, or the `~/.aws` profile. With `ROLE_ARN` unset the pod's web identity is used as it is, the way for a command that belongs to the pod's own account, such as a publish to its registry. A session chained from a role lasts an hour, shorter than a run, so the role is not assumed once and passed on as keys: every container gets an AWS config file with a profile that names the role and its source, and the SDKs in the containers assume and refresh it themselves (`scripts/aws-role.sh`). This is how a CI job in one account tests an environment in another, the way the agent's own `ROLE_ARN` works.

Four commands exist for a CI system without the GitHub actions. `test.sh report [KIND...]` runs `scripts/report.sh` from the aws image for the kinds given, else every kind the repository has, what the report workflow does. `test.sh kubeconfig` writes the contexts of the selected environments' clusters to `.infralib-test/kubeconfig` with the cloud CLI of each environment's image, and the test containers use that file unless `KUBECONFIG` is set. `test.sh nuke <cloud> [--dry-run]` runs `scripts/nuke.sh` with `nuke/<cloud>.yaml`. `test.sh publish --registries R[,R...] --release X.Y.Z` runs the OCI publish (`scripts/oci`, the same scripts the GitHub release workflow uses) from the aws image, logging in to ghcr.io (`GH_TOKEN`, `GH_ACTOR`), ECR Public or a private ECR registry (the AWS credentials, repositories created as needed; `ECR_PULL_PRINCIPALS`, comma separated IAM ARNs, gives every package repository a policy letting those principals pull, for environments whose role lives in another account than the registry), and leaves `manifest.json` and the index zip in `.infralib-test/oci-publish`; `OCI_SIGN=false` skips the cosign signatures where keyless signing has no OIDC token or no way to Sigstore.

A GitLab job runs the orchestrator from the per-cloud test image itself, which carries the docker CLI for a docker-in-docker service, with the images pulled through the job's registry mirrors (`INFRALIB_TEST_IMAGE_PREFIX`, the tool image variables of `scripts/static.sh` and `scripts/nuke.sh`).

## One version pin

`INFRALIB_TEST_VERSION` in a repository's `test.sh` is the only framework pin. `infralib-test run` aligns the repository's `go.mod` to that tag before testing (or, for `dev`, `main` and `<sha>` images, to the commit baked into the image, see `infralib-test version`), with `go mod edit -require` and `go mod tidy`, so tests compile against the framework in the image and the image's warmed Go cache always matches. The change lands in the working tree: after bumping `test.sh`, run the tests once and commit `go.mod` and `go.sum` with it. The test containers of several clouds share the checkout, so the alignment runs under a file lock (`.infralib-test/align.lock`): the first container aligns, the rest find go.mod aligned. The pull-request workflow fails when that commit is missing. `go.mod` and `go.sum` stay in the repository for editors, `go vet` and scanners. `-no-align` turns the alignment off.

## Images

`images/cli/Dockerfile` builds the small `entigolabs/entigo-infralib-test-cli` from alpine with the command, `scripts/`, `templates/` and [shackle](https://github.com/entigolabs/shackle), which the `kubeconfig` command runs from it to write the contexts of the environments' clusters for every cloud. `images/kubectl/Dockerfile` builds `entigolabs/entigo-infralib-test-kubectl` on top of `entigolabs/entigo-infralib-kubectl:latest` (kubectl, argocd, helm, shackle, the agent and its step scripts; no OpenTofu, no cloud CLI) with the Go caches warmed for the framework packages of every cloud: when the steps to run are all Kubernetes (ArgoCD) steps, as for a pull request on a k8s module, the module tests of every cloud run from it; a run with OpenTofu steps tests in the cloud's own test image. The agent itself runs from the plain agent image underneath (`entigolabs/entigo-infralib-kubectl` or `entigolabs/entigo-infralib-<cloud>`, tag `dev` with the dev test images and `latest` otherwise), which is a fraction of the size, so it starts sooner. While it runs, the orchestrator pulls the test image in the background: its lower layers are the agent image's, so only the Go toolchain and caches are left to download, and an agent run outlasts that. The plain images know one user, so the orchestrator starts the agent's container as root, opens the certificate store and shims `sudo` the way the test images do at build time, and then runs the agent in it as the executor. The agent image is `latest` rather than the exact one a released test image was built on: if it has moved on, more is downloaded and the agent is the newer one. `images/<cloud>/Dockerfile` builds `entigolabs/entigo-infralib-test-<cloud>` from the repository root on top of `entigolabs/entigo-infralib-<cloud>:latest`, adding Go, the `infralib-test` command, `scripts/`, `templates/` and this module's source under `/opt/infralib-test`, and warms the Go module and build caches with the packages a test of that cloud imports. A dependency the cache lacks is downloaded at run time (`GOFLAGS=-mod=mod`); the cache catches up on the next build. The framework module itself is never downloaded: when go.mod requires the version the image carries, the run command tests with a `-modfile` copy of go.mod that replaces the module by the image's own source under `/opt/infralib-test/src`, so a runner with no way to the Go proxy still tests; `GOPROXY` and the related variables are passed into the containers for a network with a proxy of its own. `GOTOOLCHAIN=local` means a Go bump is a `GO_VERSION` bump here, never a download in a test run. The aws image puts a wrapper of the AWS CLI first on PATH (`images/aws/bin/aws`) that answers `eks get-token` from a ten-minute cache: kubectl runs that plugin on every call and the Python CLI costs about 1.7 CPU seconds each time, so a step's parallel argocd-apps plan on a small runner made twenty concurrent kubectl calls take over thirty seconds, past the preliminary check inside `kubectl cp` that the local-source copy into the repo-server relies on. One caller fetches under a lock and the rest read the file; every other CLI call passes through.

The caches are then shrunk by `images/prune-go-caches.sh`, since an image is extracted on every runner and small files cost more than bytes: the tests and fixtures of the toolchain and of every module go (nothing builds them, and `go mod tidy` does not load tests of dependencies, so go.sum is unchanged), the module zips go, and in modules where it is worth it the packages that no framework package or test imports go too. Those modules keep their zip and are listed in `/opt/infralib-test/pruned-modules`; when a module test imports a pruned package, `infralib-test run` deletes the module directory and Go extracts it again from the zip, without network, before the tests compile. Packages compile without DWARF (`-gcflags=all=-dwarf=false`), which makes the build cache a quarter smaller; nothing debugs a test binary. For the aws image this halves the file count (42k to 20k) and takes 400 MB off the 1.9 GB.

Tags: pull request `dev`; main `<sha>` and `main`. A pull request opened by Dependabot builds every image for both architectures but pushes nothing, so it needs no secrets and never moves `dev`. Versions are made by the `Release` workflow (manual dispatch): it requires green `Go` and `Images` runs for the main commit, re-tags that commit's `<sha>` images as `vX.Y.Z` and `latest` without rebuilding, then creates the git tag and the GitHub release. A version tag therefore never exists without its images, and `latest` only moves on a release. The version is `release_version.txt` plus `.0` when its major.minor moved, else the latest patch plus one. Both workflows need `DOCKER_USERNAME` and `DOCKER_PASSWORD`.

## Workflows for module repositories

Six reusable workflows, called with `secrets: inherit`. Slack is optional: with a `SLACK_WEBHOOK_URL` secret (plus `SLACK_USERNAME` and `SLACK_ICON_EMOJI`) the main, stable, release, nuke and report workflows post failures, the release workflow also posts each published release with its notes, the report workflow posts each kind's report, and a nuke somebody dispatched is announced; without the secret nothing is posted and nothing complains. Pull request runs never post, their status is on the pull request. Credentials and regions come from the caller's secrets: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION`; `GOOGLE_CREDENTIALS`, `GOOGLE_PROJECT`, `GOOGLE_REGION`, `GOOGLE_ZONE`; `OCI_CONFIG`, `OCI_PRIVATE_KEY`, `OCI_REGION`, `OCI_COMPARTMENT_ID`; `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `AZURE_LOCATION` (a service principal; the nuke needs no location). The clouds whose secrets are set are the ones whose environments run; a job prepares credentials (`.github/actions/credentials`) only for the clouds of its environments, one environment's in the main, stable and release workflows, the environments that install the module in a pull request. The ones that run tests build the kubeconfig for EKS, GKE, OKE and AKS from the environments' cluster modules (the OKE context, which oci names `context-<cluster>-<OCID suffix>`, is renamed to the cluster name; the AKS one is fetched after an az login of the kubeconfig action's own and converted to exec kubelogin as the service principal) (`.github/actions/kubeconfig`) and upload `logs/`.

- `module-pull-request.yaml`: runs the static checks of the modules a pull request changed (one job per module, no credentials) and, once all of them pass, tests the modules one at a time, each in a per-branch step on the shared environments (k8s applications get a branch-prefixed name); a module with `pin_step` is applied to its regular step instead and its job waits for older runs testing the same module first (see `test/module.yaml`). The steps stay: recreating a cluster on every push would be wasteful, and test environments are nuked daily. `./test.sh --destroy modules/x` tears one down by hand.
- `module-main.yaml`: after a merge to main, one job per environment applies the modules the push changed under their regular names (`--in-place`) and runs their tests. Only those modules are applied: a module that did not change is left as it is, so a pinned module someone is still working on in a pull request is not put back to main by an unrelated merge. When the push changed no module (an environment file, say) every step is applied and every module is tested. The modules come from the repository's `main` branch over git, as in the release workflow, never from the checkout: a mounted path becomes a `file://` source in the ArgoCD Applications that only lives as long as the repo-server pod that received it. Paths are for pull requests and local runs. Nothing is tagged.
- `module-stable.yaml`: one job per environment that provisions the latest release of the repository and runs the tests of that release; a final `Stable` job gates on all of them. The modules come from `source` when given (for example an `oci://` registry), else from the repository itself. A dispatch can restrict the run to some `clouds` (the callers offer the same `cloud` choice as the nuke) or `environments`. Only a scheduled stable run is followed by a release: a dispatched one, partial or not, triggers nothing, and the release workflow is dispatched by hand when a release is wanted after it.
- `module-nuke.yaml`: one job per cloud that deletes everything in the test account that `nuke/<cloud>.yaml` does not keep; see Nuking the test accounts below.
- `module-report.yaml`: one job per kind of dependency (k8s, and one per cloud directory) that lists the updates available to the modules' Helm charts, Crossplane providers, OpenTofu providers and registry modules; see Reporting available updates below.
- `module-release.yaml`: one job per environment that applies `main` from the repository's git URL and tests it, then a `Release` job that tags main and creates the GitHub release. A dispatch restricted to some `clouds` or `environments` applies and tests main there and releases nothing, so a cloud can be re-run by hand without making a version. A run triggered by a stable run somebody dispatched does nothing: a `workflow_run` event carries none of that run's inputs, so scheduled or dispatched is the one distinction there is. The notes list the modules changed since the previous release, the other top-level paths that changed, and the pull requests GitHub finds between the two tags; the same notes go into the tag. The version is `release_version.txt` plus `.0` when its major.minor moved, else the latest patch plus one. One optional destination:
  - `oci_registries`: charts (`<registry>/k8s/<chart>:<version>`), OpenTofu modules (`<registry>/<type>/<module>:<version>`), an SBOM attached to each, and a cosign-signed `index:<version>` holding the released tree, `manifest.json` and an index SBOM. A chart's SBOM is a tree: the chart depends on the charts it wraps and on the images of its own templates, a wrapped chart on the images of its templates. It lists every image the chart can deploy, each with a comment that says which render it came from: the default values, each `values-<cloud>.yaml` on top of them, and one render with every `enabled: false` of the chart and its subcharts switched on, for the optional components (a combination the chart refuses is halved until its parts render). A cloud's render that fails for want of values only the agent has there is reported as a warning and adds nothing. The SBOMs name the repository owner as supplier and creator, or `oci_supplier` when given (an organisation's legal name, say). The creator tool carries the framework release that generated them (`entigo-infralib-test-sbom-vX.Y.Z`): the newest release when the workflow publishes, the pinned version with `test.sh publish`. The index SBOM lists every package, the release's container images when it has them (`oci_images`), and references each package's own SBOM as an external document, by its namespace and the SHA256 of the file. With `oci_images`, a JSON array of the container images that belong to the release (name, and per registry the repository, the digest and optionally the SBOM digests per platform), `manifest.json` also gets an `images` list, so the signed index pins the images by digest like the packages; and every image gets the release's tag (`v<version>`) and a cosign signature in its registries before the index is published: consumers learn about a release from the index and pull its images by tag, so a release whose images cannot be tagged and signed publishes no index. A tag is created or left alone when it already matches, never moved. The signature is made by this workflow's identity, like the index's, with the calling repository as the certificate's source repository; an image that already carries it is not signed again. The release notes get a Container images section with the digests and the command that verifies a signature. Images in Docker Hub need the `DOCKER_USERNAME` and `DOCKER_PASSWORD` secrets. The workflow pushes no image, the caller does (`OCI_IMAGES` for `test.sh publish`). An OpenTofu module's package is built reproducibly (sorted entries, fixed times and permissions, a fixed creation time in the manifest), so a module that did not change since the previous release keeps its digest and the new release only adds its tag, the way an unchanged image is re-tagged; its SBOM stays the one attached when the content was first published and names that release. A module digest that differs between two releases therefore means the module changed. A chart is new in every release, since its `Chart.yaml` carries the release version. Pushed to the first registry and mirrored byte-identically to the rest; ghcr.io logs in with the run's token, public.ecr.aws with the AWS secrets and creates missing repositories. The release gets `manifest.json` and the index zip as assets, which also mark completion. The agent consumes it as `oci://<registry>`. Note that OpenTofu cannot download modules from ghcr.io anonymously (ghcr denies its token probe), so an agent without source credentials should be pointed at the ECR Public mirror, as entigo-infralib's own release README does for AWS.

  An interrupted run resumes the OCI publish on the next run. The workflow outputs `version` (the tag main carries after the run) and `released` (true when the run created it), for a caller job that only a new release needs, such as retagging images with the version.

## Nuking the test accounts

Test environments are thrown away daily and provisioned again by the stable run, so that nothing accumulates and a fresh install is proven every day. `scripts/nuke.sh <cloud>` deletes everything in a cloud's test account that `nuke/<cloud>.yaml` in the repository does not keep, running the nuke tool of the cloud as a container: aws-nuke, gcp-nuke, oci-nuke or azure-nuke, versions pinned in the script. The configuration files are in the tools' own formats: which account or project, which regions, and the filters for what stays (the CI user and its keys, the DNS zones, the state keys). For AWS the script first stops the configuration recorders and empties every bucket, since aws-nuke cannot delete a bucket with versions in it, except what the configuration keeps: a bucket named in it stays with its objects, so an environment can keep a step's state along with the step, and recorders stay running when `ConfigServiceConfigurationRecorder` is among the excluded types, the landing-zone case; Oracle needs the environment prefixes, since its tenancy-scoped listers find nothing without one; for Azure the configuration's account is the tenant and the subscription to empty comes from `AZURE_SUBSCRIPTION_ID`. `--dry-run` only lists.

`module-nuke.yaml` is the reusable workflow: one job per cloud with credentials and a `nuke/<cloud>.yaml`, so that one cloud can be nuked by hand with the `clouds` input; `dry_run` to rehearse. It posts failures to Slack when a `SLACK_WEBHOOK_URL` secret exists, and announces runs somebody dispatched. The workflow checks out the framework at its own version for the script, so a repository needs no `test.sh` to nuke.

## Reporting available updates

`scripts/report.sh <kind>` lists what the modules depend on and has a newer version: for `k8s` the Helm chart dependencies of `modules/k8s/*/Chart.yaml` (classic repositories, `oci://` registries, and vendored `file://` charts followed through the `infralib.entigo.io/upstream-repo` annotation of the module's Chart.yaml) and the Crossplane provider packages in the modules' `provider.yaml` files, by the highest version tag `xpkg.upbound.io` lists to an anonymous client, so a version the registry does not serve publicly is never reported; for a cloud, the OpenTofu providers and registry modules pinned in `modules/<cloud>*/` (`modules/aws` and `modules/aws-v2` are both `aws`), the vendored modules by the version in their `vendor.yaml`. A version constraint rather than a pin is skipped, a module whose Chart.yaml says `deprecated: true` is skipped, and a dependency that cannot be looked up gets a line saying so and why: "could not be reached" with the client's own error when the registry did not answer (a firewall between the runner and it, say), "not found" when it answered without the dependency. The script then exits 1, after printing the whole report, so that a report with nothing to say because it could reach nothing fails instead of passing as "everything is current"; `test.sh report` and the report workflow pass that on as the job's result, with the report itself still in the log, the summary and the Slack message. The checks ask public registries only. A repository with checks of its own puts them in `report/<kind>.sh`, which the script runs after its own and whose output it appends; entigo-infralib's `report/aws.sh` compares the EKS AMI release versions with what SSM recommends. `scripts/report.sh --list-kinds` prints the kinds a repository has.

`module-report.yaml` is the reusable workflow: one job per kind, each posting its own Slack message when a `SLACK_WEBHOOK_URL` secret exists, so that a repository with many modules gets several readable messages rather than one long one; the reports are in the job summary either way, and a failure is posted too. The cloud credentials among the caller's secrets are passed on for the hooks. A dispatch can restrict the `kinds`. Like the nuke, the workflow checks out the framework at its own version for the script, so a repository needs no `test.sh` to report.

## Roadmap

Done: the example repository end to end on AWS, Google Cloud and Oracle; nuke and update report shipped with the framework; static checks in the pull request workflow; per-environment variable overrides (`environments/<env>.env`) and extra CA certificates. Next:

1. Migrate `entigo-infralib` (in progress on a branch).
2. Azure end to end: environments (`azure_<prefix>.yaml`), the `azure` state reader (Blob Storage of the agent's storage account in `<prefix>-<location>`), the image, the credentials and kubeconfig actions and the workflows are in place; the first real run waits for an agent release with Azure support (entigo-infralib-agent #78, merged) and the entigo-infralib Azure environments.
3. GitLab CI: done for a runner with docker-in-docker (`ROLE_ARN`, the `kubeconfig`, `nuke` and `publish` commands); the orchestrator without docker, for a runner that has none, is open.
4. Certificate verification in the route probe: the bundle with the environment's extra CAs is in place, curl still runs with `-k`; switching verification on is a one-line change once every environment's routes are known to carry valid certificates.
## Development

```
go test ./...
docker buildx build -f images/aws/Dockerfile -t entigolabs/entigo-infralib-test-aws:local .
```

The Go version of `go.mod` and of the images must agree with the Go version of the test image base; see `GO_VERSION` in the Dockerfiles.
