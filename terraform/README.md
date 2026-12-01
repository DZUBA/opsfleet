# EKS + Karpenter on AWS

This repo spins up a small but realistic Kubernetes setup on AWS: an EKS cluster in its own VPC, with
Karpenter adding and removing nodes as workloads come and go. Karpenter can launch both regular x86
instances and Graviton (arm64) instances, on Spot or On-Demand, so you get good price/performance
without having to manage node groups by hand.

It's a proof of concept. Everything works end to end, but a few things are simplified on purpose (more
on that at the bottom).

## What gets created

- **A new VPC** across three availability zones, with public and private subnets. Nodes live in the
  private subnets; a single NAT gateway gives them outbound internet access.
- **An EKS cluster** on the latest Kubernetes version (1.37 at the time of writing). Whoever runs
  `terraform apply` becomes cluster admin.
- **A small "system" node group**: two Graviton `m7g.large` instances. This is where Karpenter itself
  and CoreDNS run. It's tainted so normal workloads don't land there.
- **Karpenter**, plus one node pool that's allowed to launch amd64 or arm64, Spot or On-Demand
  instances. When pods can't be scheduled, Karpenter picks the cheapest instance that fits them.
  When nodes sit empty or half-used, it removes or replaces them.

```
                   VPC (10.0.0.0/16, 3 AZs)
 ┌─────────────────────────────────────────────────────────────┐
 │ public subnets:  NAT gateway, load balancers                │
 │ private subnets:                                            │
 │   ┌──────────────────────┐     ┌─────────────────────────┐  │
 │   │ "system" nodes (arm) │     │ nodes Karpenter creates │  │
 │   │   karpenter, coredns │ >   │  x86 or Graviton        │  │
 │   └──────────────────────┘     │  Spot or On-Demand      │  │
 │                                └─────────────────────────┘  │
 └─────────────────────────────────────────────────────────────┘
```

## Deploying it

You'll need Terraform 1.9+, AWS CLI v2 logged into the target account, and `kubectl`. The account
needs permissions to create VPC, EKS, IAM, SQS and EventBridge resources.

```bash
cd terraform
terraform init
terraform plan -out tfplan
terraform apply tfplan
```

It takes roughly 15–20 minutes, most of it waiting for the EKS control plane.

By default everything goes to `eu-west-1` and the cluster is called `poc-eks`. To change that, pass
`-var aws_region=... -var cluster_name=...` or put them in a `terraform.tfvars` file. The other inputs
are listed in `variables.tf`.

One thing to watch: Spot needs a service-linked role (`AWSServiceRoleForEC2Spot`) in the account. The
code creates it for you. If your account already has it, apply will fail on that resource; just set
`create_spot_service_linked_role = false` and run again.

Once it's done, point `kubectl` at the cluster and look around:

```bash
terraform output -raw configure_kubectl | sh

kubectl get nodes                                        # just the two system nodes for now
kubectl -n karpenter get pods                            # Karpenter controller, 2 replicas
kubectl get nodepool,ec2nodeclass                        # both called "default", READY=True
```

## For developers: running on x86 or Graviton

You don't need to know anything about node groups or instance types. Deploy your app as usual and
tell Kubernetes what kind of machine you want with a `nodeSelector`. Karpenter sees the pending pods
and starts a matching node, usually in under a minute.

| I want my pods on… | add this `nodeSelector` |
|---|---|
| x86 (Intel/AMD) | `kubernetes.io/arch: amd64` |
| Graviton (ARM) | `kubernetes.io/arch: arm64` |
| Spot only (cheaper, can be interrupted) | `karpenter.sh/capacity-type: spot` |
| On-Demand only | `karpenter.sh/capacity-type: on-demand` |
| Whatever's cheapest | nothing |

For example, a Deployment that runs on Graviton:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: my-app
spec:
  replicas: 3
  selector:
    matchLabels: { app: my-app }
  template:
    metadata:
      labels: { app: my-app }
    spec:
      nodeSelector:
        kubernetes.io/arch: arm64      # change to amd64 for x86
      containers:
        - name: app
          image: public.ecr.aws/nginx/nginx:1.27
          resources:
            requests: { cpu: 500m, memory: 512Mi }
```

Always set resource requests. Karpenter uses them to decide how big a node to launch.

There are ready-made examples in `examples/` you can try:

```bash
kubectl apply -f examples/deployment-x86.yaml            # x86
kubectl apply -f examples/deployment-graviton.yaml       # Graviton
kubectl apply -f examples/deployment-graviton-spot.yaml  # Graviton on Spot
kubectl apply -f examples/deployment-any.yaml            # no preference, cheapest wins

# watch the new nodes appear and see what they are
kubectl get nodes -L kubernetes.io/arch,karpenter.sh/capacity-type,node.kubernetes.io/instance-type -w
```

If you'd rather *prefer* Graviton but still run on x86 when ARM capacity isn't available, use a soft
affinity instead of a `nodeSelector`:

```yaml
      affinity:
        nodeAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              preference:
                matchExpressions:
                  - { key: kubernetes.io/arch, operator: In, values: ["arm64"] }
```

**Your image has to support the CPU architecture.** An x86-only image on a Graviton node crashes with
`exec format error`. The easiest fix is to build one image for both:

```bash
docker buildx build --platform linux/amd64,linux/arm64 -t <registry>/<app>:<tag> --push .
```

You can check what an existing image supports with `docker buildx imagetools inspect <image>`.

When you scale down or delete your Deployment, Karpenter notices the idle nodes and removes them
within a minute or two. If AWS reclaims a Spot instance, Karpenter gets a two-minute warning, drains
the node and starts a replacement.

## Tearing it down

Karpenter's nodes are created by Karpenter, not by Terraform, so Terraform doesn't know about them.
Remove your workloads first and let Karpenter clean up its nodes, then destroy:

```bash
kubectl delete -f examples/        # plus anything else you deployed
kubectl get nodeclaims             # wait until this is empty
terraform destroy
```

If you skip that step, leftover instances can block VPC deletion. Find them in the EC2 console by the
`karpenter.sh/nodepool` tag, terminate them, and run `terraform destroy` again.

## Why it's built this way

- **Karpenter runs on its own small node group.** If Karpenter ran on nodes it manages, it could
  scale away the node it's running on. The system nodes are Graviton because that's the cheapest way
  to keep a small always-on baseline.
- **One node pool for both architectures.** Developers choose with standard Kubernetes labels, and
  anything without a preference lands on the cheapest option, which is usually Graviton Spot. Separate
  pools would only be worth it if they needed different limits, taints or AMIs.
- **Spot first, On-Demand as backup.** The pool allows both, and Karpenter falls back to On-Demand
  when Spot isn't available. Allowing a wide range of instance families (c, m, r, 6th generation and
  newer) makes it much more likely Spot capacity is there.
- **EKS Pod Identity for Karpenter's AWS access**, rather than IRSA. It's AWS's newer, simpler
  option: no OIDC trust policies or service account annotations. IRSA would work just as well.
- **Secure node defaults**: Amazon Linux 2023, IMDSv2 required, encrypted disks.

## What I'd change before production

This is a POC, so a few corners are cut on purpose:

- **State is local.** For a team you'd want an S3 backend with locking, and plan/apply running in CI.
- **The cluster API is public**, to make it easy to try out. In production I'd make it private or
  restrict it to known IPs.
- **There's one NAT gateway**, which saves money but means one AZ outage cuts outbound traffic for
  everything. Set `single_nat_gateway = false` for one per AZ.
- **The node AMI follows `@latest`.** In production I'd pin a specific version so OS updates roll out
  when we decide, not whenever AWS publishes one.
- **Not set up yet:** PodDisruptionBudgets for apps, monitoring for Karpenter, and GitOps
  (Argo CD/Flux) for node pools and app manifests.
