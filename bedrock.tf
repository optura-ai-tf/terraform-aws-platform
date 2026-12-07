# =============================================================================
# Amazon Bedrock resources
#
# --- AgentCore Web Search gateway (opt-in) ---
#
# An AgentCore Gateway (AWS_IAM, MCP) with the AWS web-search connector as its
# one target. A LiteLLM proxy's `agentcore` search provider calls the gateway
# URL, SigV4-signed with its workload role. The roles named in
# agentcore_web_search_pod_identity_roles / _irsa_roles get InvokeGateway on
# this gateway only.
# =============================================================================

locals {
  agentcore_web_search_name = "${local.name_prefix}-web-search"
}

resource "aws_iam_role" "web_search_gateway" {
  count = var.agentcore_web_search_enabled ? 1 : 0

  name = "${local.agentcore_web_search_name}-gateway"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "bedrock-agentcore.amazonaws.com" }
        Action    = "sts:AssumeRole"
        # A name pattern, not the gateway ARN: the gateway needs this role first.
        Condition = {
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
          ArnLike = {
            "aws:SourceArn" = "arn:aws:bedrock-agentcore:${var.region}:${data.aws_caller_identity.current.account_id}:gateway/${local.agentcore_web_search_name}-*"
          }
        }
      }
    ]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy" "web_search_gateway" {
  count = var.agentcore_web_search_enabled ? 1 : 0

  name = "web-search-gateway"
  role = aws_iam_role.web_search_gateway[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "InvokeGateway"
        Effect   = "Allow"
        Action   = "bedrock-agentcore:InvokeGateway"
        Resource = aws_bedrockagentcore_gateway.web_search[0].gateway_arn
      },
      {
        Sid      = "InvokeWebSearch"
        Effect   = "Allow"
        Action   = "bedrock-agentcore:InvokeWebSearch"
        Resource = "arn:aws:bedrock-agentcore:${var.region}:aws:tool/web-search.v1"
      }
    ]
  })
}

resource "aws_bedrockagentcore_gateway" "web_search" {
  count = var.agentcore_web_search_enabled ? 1 : 0

  name            = local.agentcore_web_search_name
  description     = "AgentCore Web Search for the LiteLLM gateway's agentcore-search tool."
  role_arn        = aws_iam_role.web_search_gateway[0].arn
  authorizer_type = "AWS_IAM"
  protocol_type   = "MCP"

  tags = local.common_tags
}

# The target name gives the MCP tool `web-search-tool___WebSearch`, the name
# LiteLLM calls by default.
resource "aws_bedrockagentcore_gateway_target" "web_search" {
  count = var.agentcore_web_search_enabled ? 1 : 0

  name               = "web-search-tool"
  gateway_identifier = aws_bedrockagentcore_gateway.web_search[0].gateway_id

  # The target calls the connector with the gateway role from the first request.
  depends_on = [aws_iam_role_policy.web_search_gateway]

  credential_provider_configuration {
    gateway_iam_role {}
  }

  target_configuration {
    mcp {
      connector {
        source {
          connector_id = "web-search"
          version      = var.agentcore_web_search_connector_version
        }

        # The API rejects a configuration without parameterValues, and the
        # provider omits it when unset.
        configuration {
          name             = "WebSearch"
          parameter_values = jsonencode({})
        }
      }
    }
  }
}

# --- Callers ---
# Added to the named roles' own policies by aws_iam_policy.pod_identity and
# aws_iam_policy.irsa.

locals {
  agentcore_web_search_statements = var.agentcore_web_search_enabled ? [
    {
      sid        = "AgentCoreWebSearchGateway"
      effect     = "Allow"
      actions    = ["bedrock-agentcore:InvokeGateway"]
      resources  = [aws_bedrockagentcore_gateway.web_search[0].gateway_arn]
      conditions = []
    },
  ] : []
}
