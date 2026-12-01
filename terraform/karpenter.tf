# ---------------------------------------------------------------------------
# Karpenter: controller IAM, node IAM role + access entry, SQS interruption
# queue and EventBridge rules (one module call), then three Helm releases:
# CRDs -> controller -> NodePool/EC2NodeClass (local chart).
#
# Module inputs verified against terraform-aws-modules/eks/aws v21.30.2
# (modules/karpenter/variables.tf, policy.tf), not written from memory.
# ---------------------------------------------------------------------------

variable "create_spot_service_linked_role" {
  description = "Create the AWSServiceRoleForEC2Spot service-linked role. Spot launches fail without it; set false if the account already has it (creation errors on duplicates)."
  type        = bool
  default     = true
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "~> 21.30"

  cluster_name = module.eks.cluster_name
  create_pod_identity_association = true
  namespace                       = "karpenter"
  service_account                 = "karpenter"

  iam_role_name                 = "${var.cluster_name}-karpenter"
  iam_role_use_name_prefix      = false
  node_iam_role_name            = "${var.cluster_name}-karpenter-node"
  node_iam_role_use_name_prefix = false

  node_iam_role_additional_policies = {
    AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  queue_name = "${var.cluster_name}-karpenter"

  create_access_entry = true

  tags = local.tags
}

resource "aws_iam_service_linked_role" "spot" {
  count = var.create_spot_service_linked_role ? 1 : 0

  aws_service_name = "spot.amazonaws.com"
}

resource "helm_release" "karpenter_crd" {
  name             = "karpenter-crd"
  repository       = "oci://public.ecr.aws/karpenter"
  chart            = "karpenter-crd"
  version          = var.karpenter_chart_version
  namespace        = "karpenter"
  create_namespace = true
  atomic           = true

  depends_on = [module.eks]
}

resource "helm_release" "karpenter" {
  name       = "karpenter"
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = var.karpenter_chart_version
  namespace  = "karpenter"
  skip_crds = true
  atomic    = true

  values = [
    yamlencode({
      settings = {
        clusterName       = module.eks.cluster_name
        clusterEndpoint   = module.eks.cluster_endpoint
        interruptionQueue = module.karpenter.queue_name
      }

      serviceAccount = {
        name = module.karpenter.service_account
      }

      replicas = 2

      controller = {
        resources = {
          requests = { cpu = "200m", memory = "512Mi" }
          limits   = { memory = "512Mi" }
        }
      }
      nodeSelector = {
        "node-role" = "system"
      }
      tolerations = [
        {
          key      = "CriticalAddonsOnly"
          operator = "Exists"
          effect   = "NoSchedule"
        }
      ]
      affinity = {
        nodeAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = {
            nodeSelectorTerms = [
              {
                matchExpressions = [
                  {
                    key      = "karpenter.sh/nodepool"
                    operator = "DoesNotExist"
                  }
                ]
              }
            ]
          }
        }
      }

      priorityClassName = "system-cluster-critical"
    })
  ]

  depends_on = [
    helm_release.karpenter_crd,
    module.karpenter,
  ]
}

resource "helm_release" "karpenter_nodepools" {
  name      = "karpenter-nodepools"
  chart     = "${path.module}/charts/karpenter-nodepools"
  namespace = "karpenter"
  atomic    = true

  values = [
    yamlencode({
      clusterName = module.eks.cluster_name
      nodeRole    = module.karpenter.node_iam_role_name
      tags        = local.tags
    })
  ]

  depends_on = [
    helm_release.karpenter,
    aws_iam_service_linked_role.spot,
  ]
}
