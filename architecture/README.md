# Innovate Inc. – Cloud Architecture

Innovate Inc. has a web app with a React frontend, a Flask REST API and a PostgreSQL database. This document
describes how I would run it on AWS using EKS (managed Kubernetes).

The goal is to keep it simple and cheap at the start, when there are only a few hundred users a day, while
making sure it can grow to millions of users without being rebuilt. The app handles sensitive user data, so
security is part of every decision below.

## High-level diagram

![High-level architecture](diagrams/innovate-inc.png)

The source file is [`diagrams/innovate-inc.drawio`](diagrams/innovate-inc.drawio). It can be opened in
[app.diagrams.net](https://app.diagrams.net).

How a request goes through the system:

1. The user opens the site. Route 53 points the domain to CloudFront.
2. AWS WAF on CloudFront blocks common attacks and limits how many requests one IP can send.
3. The React app is static files, so CloudFront serves it from a private S3 bucket.
4. Calls to `/api/*` go to an Application Load Balancer, and from there to the Flask pods on EKS.
5. The API talks to Aurora PostgreSQL, which sits in its own database subnets with no internet access.

## 1. Cloud environment structure

I'd use AWS Organizations with 6 accounts:

| Account | What it's for |
|---|---|
| management | Organization, billing and single sign-on (IAM Identity Center). Nothing else runs here. |
| security | CloudTrail logs from all accounts, plus locked copies of the database backups. |
| shared-services | ECR (container images), Terraform state, CI/CD roles. |
| dev | Development. Small, cheap, test data only. |
| staging | Same as prod but smaller. Used to test releases before they go live. |
| prod | Production with real user data. |

Separate accounts are the easiest way to keep environments apart. If someone breaks something in dev or a dev
key leaks, prod data is still safe. Keeping logs and backup copies in the security account means that even an
admin in prod can't delete them.

It also helps with billing: there is one invoice for the whole organization, but you can see how much each
environment costs, and set a budget alert per account.

For access, people log in once through IAM Identity Center with MFA. They get a role in each account, for
example full access in dev and read-only in prod. Nobody has IAM users or long-lived access keys. A few
Service Control Policies set rules for all accounts, such as which regions can be used and that nobody can
turn off CloudTrail or GuardDuty.

AWS accounts are free, so putting everything into one account wouldn't save money. It would only mix test and
real data and make permissions more complicated.

## 2. Network design

### VPC

Each environment has its own VPC in one region (whichever is closest to the users), spread across 3
Availability Zones. The IP ranges don't overlap (dev `10.10.0.0/16`, staging `10.20.0.0/16`, prod
`10.30.0.0/16`), in case we ever need to connect them.

Every AZ has three subnets. Example for prod:

| Subnet | CIDR (AZ A / B / C) | What's inside | Internet |
|---|---|---|---|
| Public | `10.30.0.0/24`, `10.30.1.0/24`, `10.30.2.0/24` | Load balancer, NAT gateways | yes |
| Private | `10.30.32.0/19`, `10.30.64.0/19`, `10.30.96.0/19` | EKS nodes and pods | outbound only (via NAT) |
| Database | `10.30.8.0/24`, `10.30.9.0/24`, `10.30.10.0/24` | Aurora | no |

The private subnets are big because on EKS every pod gets its own IP from the VPC.

Prod has a NAT gateway in each AZ, so if one AZ goes down the other two still have outbound internet. Dev only
needs one NAT gateway, which saves money. VPC endpoints for S3, ECR, Secrets Manager and CloudWatch keep that
traffic inside AWS and reduce NAT costs.

### Securing the network

The only public entry point is CloudFront. AWS WAF and Shield Standard protect it, and it uses TLS
certificates from ACM. The load balancer accepts traffic only from CloudFront: its security group allows only
the CloudFront IP range, and CloudFront also sends a secret header that the ALB checks.

Nothing else has a public IP. The EKS nodes and pods are in private subnets, and the database subnets have no
route to the internet at all.

Security groups allow only the connections that are needed:

- CloudFront → ALB on 443
- ALB → EKS nodes on the app port
- EKS nodes → Aurora on 5432

Inside the cluster, Kubernetes NetworkPolicies block all traffic between pods by default and allow only what
the app needs. The EKS API is private in staging and prod, and engineers reach it over a VPN.

All traffic is encrypted with TLS, including the connection from the app to the database. Data at rest is
encrypted with KMS.

VPC Flow Logs and WAF logs go to CloudWatch, and CloudTrail goes to the security account. GuardDuty watches
for suspicious activity.

## 3. Compute platform

### EKS

There is one EKS cluster per environment. AWS runs the Kubernetes control plane, so we don't have to manage
it ourselves.

Only the Flask API runs on Kubernetes. The React frontend is just static files, and serving it from S3 +
CloudFront is cheaper and scales by itself.

Add-ons we install in each cluster:

- AWS Load Balancer Controller – creates the ALB from a Kubernetes Ingress
- Cluster Autoscaler – adds and removes nodes
- metrics-server – needed for pod autoscaling
- External Secrets – pulls DB passwords and keys from Secrets Manager
- Argo CD – deploys the app

Engineers log in to the cluster through IAM Identity Center (EKS access entries). Pods get AWS permissions
through EKS Pod Identity, so there are no AWS keys inside containers. The app runs in its own namespace.

### Node groups

I'd use EKS managed node groups, where AWS takes care of creating and updating the EC2 instances. There are two
groups:

- **system** – 2 × `m6i.large`, On-Demand, in different AZs. Runs CoreDNS, the LB Controller, Argo CD, Cluster
  Autoscaler and External Secrets. A taint keeps app pods off these nodes.
- **app** – `m6i.large` / `m6i.xlarge` for the Flask API pods. In prod it's On-Demand, starting at 3 nodes and
  growing up to 20. In dev and staging it uses Spot instances, which are much cheaper. Losing a node there
  for a minute is not a problem.

Both groups span all 3 AZs. Node updates are rolling, one node at a time.

### Scaling

Scaling happens at two levels:

- **Pods.** A Horizontal Pod Autoscaler adds API pods when average CPU goes over ~70%. Prod always has at
  least 3 pods, one per AZ.
- **Nodes.** When new pods don't fit on the existing nodes, Cluster Autoscaler adds a node. When nodes are
  mostly empty, it removes them.

Pods are spread across AZs, and a PodDisruptionBudget keeps at least 2 API pods running during node updates.

This setup works for a few hundred users and for millions. As traffic grows we mostly just raise the max
limits. Later we could scale on requests per second instead of CPU.

### Resource allocation

Every container has CPU and memory requests. Kubernetes and the autoscalers make their decisions based on
these numbers, so they have to be set. Memory limit is the same as the request. There's no CPU limit, because
CPU throttling makes the API slow.

A reasonable starting point for the API pod is `cpu: 500m` and `memory: 512Mi`, with 2–4 Gunicorn workers.
We'll tune it once we see real usage in CloudWatch.

Each namespace has a ResourceQuota (total limit) and a LimitRange (default requests for pods that don't set
them). All pods have readiness and liveness probes, so traffic only goes to healthy pods.

### Containers and deployment

**Building images.** The Dockerfile is multi-stage: the first stage installs dependencies, and the final
image (based on `python:3.12-slim`) has only the app. The container runs as a non-root user, dependency
versions are pinned, and there are no secrets in the image. Each image is tagged with the git commit SHA, so
we always know exactly what's running. We never use `latest`.

**Registry.** Images are stored in ECR in the shared-services account, and all environments pull from there.
Tags are immutable, every image is scanned for vulnerabilities on push, and a lifecycle policy deletes old
images.

**Deploying.** The flow looks like this:

```
PR → GitHub Actions (tests, scan, build) → ECR → new tag committed to Git → Argo CD
     → dev (auto) → staging (auto) → prod (after approval)
```

- On every pull request, GitHub Actions runs linting, unit tests and a dependency scan.
- After merge to `main`, it builds the image, scans it with Trivy and pushes it to ECR. GitHub logs in to AWS
  with OIDC, so no AWS keys are stored in GitHub.
- The pipeline then commits the new image tag to a Git repo with the Helm values for each environment.
- Argo CD in each cluster watches that repo and deploys the changes. Dev and staging update automatically,
  and prod updates once someone approves the PR.
- Deploys are rolling updates: new pods have to pass health checks before old ones are removed. To roll
  back, we revert the commit.
- Database migrations (Alembic) run as a Kubernetes Job before the new version starts. They are written so
  the old version of the app still works with the new schema.
- The frontend is built with `npm run build`, uploaded to S3, and then the CloudFront cache is cleared.

All infrastructure is written in Terraform. Changes go through pull requests too: `plan` runs on the PR, and
`apply` runs after approval.

## 4. Database

### Why Aurora PostgreSQL

I'd go with Amazon Aurora PostgreSQL. It's fully managed and works like normal PostgreSQL, so the Flask code
doesn't need any changes. It keeps 6 copies of the data across 3 AZs and fails over fast (usually under 30
seconds). It can have up to 15 read replicas when traffic grows, and can later be extended to a second region.

Other options I considered:

- **RDS for PostgreSQL** would also work and is a bit cheaper at the start. But it's weaker on read scaling
  and failover, and we'd probably have to migrate later.
- **Running PostgreSQL in Kubernetes** means handling backups, failover and upgrades ourselves, for the most
  sensitive data we have. That doesn't make sense for a small team with little cloud experience.

### Setup

Prod has a writer and a reader in different AZs. We start with a small instance size and make it bigger, or
add more readers, as needed. Dev and staging have one small instance each. Aurora Serverless v2 is also an
option there, since it scales down when nobody is using it.

The database runs only in the database subnets, and its security group allows connections only from the EKS
nodes. Data is encrypted with KMS, and connections must use TLS. The password is kept in Secrets Manager and
rotated automatically. The app connects with its own user that has only the permissions it needs.

### Backups

- Aurora's automatic backups let us restore to any point in time within the last 35 days (7 days in dev and
  staging).
- AWS Backup takes a daily snapshot, and we keep a monthly one for a year.
- Snapshots are copied to the security account and to a second region, and are locked so they can't be
  deleted. That way there's still a copy if the prod account is compromised or the whole region goes down.
- Once a month we restore the latest snapshot to a test environment to make sure the backups actually work.

### High availability

Because Aurora keeps 6 copies of the data across 3 AZs, losing a whole AZ doesn't lose any data. If the
writer fails, Aurora promotes the reader to be the new writer, usually in less than 30 seconds. The app
connects through the cluster endpoint, so it doesn't need any changes when this happens. The reader can also
take read-only queries off the writer.

### Disaster recovery

| What breaks | What we do | Data lost | Time to recover |
|---|---|---|---|
| Database instance | Aurora fails over to the reader automatically | none | under a minute |
| Whole AZ | Aurora fails over; EKS keeps running in the other two AZs | none | a few minutes |
| Bad data (e.g. a broken migration) | Point-in-time restore to a new cluster | a few minutes | about an hour |
| Whole region | Restore from the snapshot copy in the second region, rebuild infra with Terraform | up to 24 hours | a few hours |

If the business later needs faster recovery from a region outage, we can add Aurora Global Database. It
keeps a live copy in another region with about a second of lag, and switching over takes minutes.
