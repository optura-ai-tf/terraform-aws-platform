# =============================================================================
# EKS Pod Identity — IAM Roles, Policies, and Associations
#
# Each entry in local.pod_identity_roles (var.pod_identity_roles plus the
# built-in `intent` entry when bedrock_enabled) creates an EKS Pod Identity Association
# (namespace + ServiceAccount → IAM role). Entries with policy_statements are
# fully managed here: this module also creates the IAM role (trusted by
# pods.eks.amazonaws.com) and its IAM policy. Entries with role_arn bind to a
# pre-existing, externally-managed role and create only the association.
#
# The Pod Identity Agent addon (eks-addons.tf) must be installed for
# credentials to be injected into pods.
#
# Pod Identity requires exact-match (namespace, service_account)
# tuples — wildcards are not supported by the AWS API. For wildcard
# namespace matching (when namespaces churn at the Kubernetes layer
# without a terraform apply), see irsa.tf.
# =============================================================================

locals {
  # Built-in permissions for the platform's `core/intent` workload when
  # bedrock_enabled: Bedrock model invocation, Bedrock Marketplace
  # subscriptions, and AgentCore web search and code interpreter.
  bedrock_policy_statements = [
    {
      sid     = "PlatformBedrockInvoke"
      effect  = "Allow"
      actions = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
      resources = [
        "arn:aws:bedrock:*::foundation-model/*",
        "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:inference-profile/*",
        "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:application-inference-profile/*",
      ]
      conditions = []
    },
    {
      sid    = "PlatformBedrockMarketplace"
      effect = "Allow"
      # Subscribe lets the first invoke of a Marketplace model enable it. It is
      # account-wide: Marketplace actions have no resource-level scoping.
      actions    = ["aws-marketplace:ViewSubscriptions", "aws-marketplace:Subscribe"]
      resources  = ["*"]
      conditions = []
    },
    {
      sid        = "PlatformAgentCoreWebSearch"
      effect     = "Allow"
      actions    = ["bedrock-agentcore:InvokeWebSearch"]
      resources  = ["arn:aws:bedrock-agentcore:*:aws:tool/web-search*"]
      conditions = []
    },
    {
      sid     = "PlatformAgentCoreCodeInterpreter"
      effect  = "Allow"
      actions = ["bedrock-agentcore:StartCodeInterpreterSession", "bedrock-agentcore:InvokeCodeInterpreter", "bedrock-agentcore:StopCodeInterpreterSession"]
      # The AWS-managed aws.codeinterpreter.v1 and custom interpreters in this account.
      resources  = ["arn:aws:bedrock-agentcore:*:aws:code-interpreter/*", "arn:aws:bedrock-agentcore:*:${data.aws_caller_identity.current.account_id}:code-interpreter-custom/*"]
      conditions = []
    },
  ]

  # A caller-defined `intent` entry that binds its own role (role_arn) is left
  # alone. Otherwise the built-in statements are added to the caller's.
  bedrock_intent_role = (
    var.bedrock_enabled && try(var.pod_identity_roles["intent"].role_arn, null) == null ? {
      intent = {
        namespace         = try(var.pod_identity_roles["intent"].namespace, "core")
        service_account   = try(var.pod_identity_roles["intent"].service_account, "intent")
        role_arn          = null
        policy_statements = concat(try(var.pod_identity_roles["intent"].policy_statements, []), local.bedrock_policy_statements)
      }
    } : {}
  )

  # The LiteLLM gateway's native code execution keeps its files under this
  # prefix of the general storage bucket (gitops AWS_S3_BUCKET_NAME).
  litellm_code_execution_prefix = "litellm-gateway"
  storage_general_bucket_arn    = one(aws_s3_bucket.storage[*].arn)

  litellm_code_execution_sids = ["PlatformLiteLLMCodeInterpreter", "PlatformLiteLLMCodeExecutionFiles", "PlatformLiteLLMCodeExecutionList", "PlatformLiteLLMCodeExecutionKMS"]

  litellm_code_execution_policy_statements = !var.storage_general_enabled ? [] : concat(
    [
      {
        sid        = "PlatformLiteLLMCodeInterpreter"
        effect     = "Allow"
        actions    = ["bedrock-agentcore:StartCodeInterpreterSession", "bedrock-agentcore:InvokeCodeInterpreter", "bedrock-agentcore:StopCodeInterpreterSession", "bedrock-agentcore:GetCodeInterpreterSession"]
        resources  = ["arn:aws:bedrock-agentcore:${var.region}:aws:code-interpreter/aws.codeinterpreter.v1"]
        conditions = []
      },
      {
        sid        = "PlatformLiteLLMCodeExecutionFiles"
        effect     = "Allow"
        actions    = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        resources  = ["${local.storage_general_bucket_arn}/${local.litellm_code_execution_prefix}/*"]
        conditions = []
      },
      {
        sid       = "PlatformLiteLLMCodeExecutionList"
        effect    = "Allow"
        actions   = ["s3:ListBucket"]
        resources = [local.storage_general_bucket_arn]
        # A HeadObject has no s3:prefix, so this grant does not apply to it:
        # a missing file answers 403, not 404. `conditions = []` lifts the limit.
        conditions = [{ test = "StringLike", variable = "s3:prefix", values = ["${local.litellm_code_execution_prefix}/*"] }]
      },
    ],
    var.storage_general_encryption_type == "aws:kms" ? [
      {
        sid        = "PlatformLiteLLMCodeExecutionKMS"
        effect     = "Allow"
        actions    = ["kms:GenerateDataKey", "kms:Decrypt"]
        resources  = [one(aws_kms_key.s3_storage[*].arn)]
        conditions = []
      },
    ] : [],
  )

  pod_identity_roles = merge(var.pod_identity_roles, local.bedrock_intent_role)

  # Entries this module fully manages (creates IAM role + policy). Entries that
  # set role_arn instead bind to an externally-managed role — association only.
  pod_identity_managed = { for k, v in local.pod_identity_roles : k => v if v.role_arn == null }

  litellm_code_execution_pod_identity_targets = (
    !var.litellm_code_execution_enabled ? [] :
    var.litellm_code_execution_pod_identity_roles != null ? var.litellm_code_execution_pod_identity_roles :
    [for k in ["litellm"] : k if contains(keys(local.pod_identity_managed), k)]
  )
  litellm_code_execution_irsa_targets = (
    !var.litellm_code_execution_enabled ? [] :
    var.litellm_code_execution_irsa_roles != null ? var.litellm_code_execution_irsa_roles :
    [for k in ["litellm"] : k if contains(keys(var.irsa_roles), k)]
  )
}

# --- IAM Role per service ---
# Trust policy allows EKS Pod Identity to assume the role and tag sessions.

resource "aws_iam_role" "pod_identity" {
  for_each = local.pod_identity_managed

  name = "eks-pod-${each.key}-${local.name_prefix}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "pods.eks.amazonaws.com"
        }
        Action = [
          "sts:AssumeRole",
          "sts:TagSession"
        ]
        Condition = {
          ArnLike = {
            "aws:SourceArn" = aws_eks_cluster.main.arn
          }
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })

  tags = merge(
    local.common_tags,
    {
      Name    = "eks-pod-${each.key}-${local.name_prefix}"
      Service = each.key
    }
  )
}

# --- IAM Policy per service ---
# Permissions are defined by the entry's policy_statements; a Deny statement
# caps what the role can do regardless of any Allow.

resource "aws_iam_policy" "pod_identity" {
  for_each = local.pod_identity_managed

  name        = "eks-pod-${each.key}-${local.name_prefix}"
  description = "Pod Identity policy for ${each.key} on ${local.name_prefix}"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      for stmt in concat(
        each.value.policy_statements,
        contains(local.litellm_code_execution_pod_identity_targets, each.key) ? local.litellm_code_execution_policy_statements : [],
        contains(var.agentcore_web_search_pod_identity_roles, each.key) ? local.agentcore_web_search_statements : [],
        ) : merge(
        {
          Sid      = stmt.sid
          Effect   = stmt.effect
          Action   = stmt.actions
          Resource = stmt.resources
        },
        # Omitted rather than null when empty, so statements without
        # conditions render exactly as before and existing policies see no diff.
        length(stmt.conditions) > 0 ? {
          Condition = {
            for test in distinct(stmt.conditions[*].test) : test => {
              for c in stmt.conditions : c.variable => c.values if c.test == test
            }
          }
        } : {}
      )
    ]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "pod_identity" {
  for_each = local.pod_identity_managed

  role       = aws_iam_role.pod_identity[each.key].name
  policy_arn = aws_iam_policy.pod_identity[each.key].arn
}

# --- Pod Identity Association per service ---
# Links a Kubernetes ServiceAccount to an IAM role. The Pod Identity Agent
# on the node intercepts the credential chain and injects temporary
# credentials into pods running under that ServiceAccount.

resource "aws_eks_pod_identity_association" "pod_identity" {
  for_each = local.pod_identity_roles

  cluster_name    = aws_eks_cluster.main.name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = coalesce(each.value.role_arn, try(aws_iam_role.pod_identity[each.key].arn, null))

  tags = merge(
    local.common_tags,
    {
      Name    = "eks-pod-${each.key}-${local.name_prefix}"
      Service = each.key
    }
  )

  depends_on = [
    aws_eks_addon.pod_identity_agent
  ]
}
