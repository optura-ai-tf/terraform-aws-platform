# Plans the opt-in AgentCore web search gateway against mocked providers. Off by
# default it must create nothing; on, each named role's own policy gets
# InvokeGateway and other roles' policies stay unchanged.
# Run: terraform test

mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c"], zone_ids = ["use1-az1", "use1-az2", "use1-az3"] }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "000000000000" }
  }
}
# The policies embed the gateway ARN, so it must be known at plan.
override_resource {
  target          = aws_bedrockagentcore_gateway.web_search
  override_during = plan
  values = {
    gateway_arn = "test-web-search-gateway-arn"
  }
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "local" {}
mock_provider "tls" {}
mock_provider "http" {
  mock_data "http" {
    defaults = { response_body = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}

variables {
  environment  = "dev"
  region       = "us-east-1"
  project_name = "test"
  access_mode  = "vpn"

  pod_identity_roles = {
    litellm = {
      namespace       = "litellm"
      service_account = "litellm"
      policy_statements = [
        { sid = "InvokeModels", actions = ["bedrock:InvokeModel"], resources = ["*"] },
      ]
    }
    external = {
      namespace       = "other"
      service_account = "other"
      role_arn        = "arn:aws:iam::123456789012:role/external"
    }
  }

  irsa_roles = {
    litellm = {
      namespace_pattern = "default"
      service_account   = "litellm"
      policy_statements = [
        { sid = "InvokeModels", actions = ["bedrock:InvokeModel"], resources = ["*"] },
      ]
    }
  }
}

run "off_by_default" {
  command = plan

  assert {
    condition     = length(aws_bedrockagentcore_gateway.web_search) == 0
    error_message = "no gateway may be created unless agentcore_web_search_enabled is true"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[*].Sid == ["InvokeModels"] && jsondecode(aws_iam_policy.irsa["litellm"].policy).Statement[*].Sid == ["InvokeModels"]
    error_message = "no caller grant may be added unless agentcore_web_search_enabled is true"
  }

  assert {
    condition     = output.agentcore_web_search_gateway_url == null
    error_message = "the gateway URL output must be null when disabled"
  }
}

run "enabled_grants_named_roles_only" {
  command = plan

  variables {
    agentcore_web_search_enabled            = true
    agentcore_web_search_pod_identity_roles = ["litellm"]
    agentcore_web_search_irsa_roles         = ["litellm"]
  }

  assert {
    condition     = aws_bedrockagentcore_gateway.web_search[0].name == "test-dev-web-search"
    error_message = "the gateway is named <project>-<environment>-web-search"
  }

  assert {
    condition     = aws_bedrockagentcore_gateway.web_search[0].authorizer_type == "AWS_IAM"
    error_message = "the gateway must authorize callers with IAM"
  }

  assert {
    condition     = aws_bedrockagentcore_gateway_target.web_search[0].name == "web-search-tool"
    error_message = "the target name sets the MCP tool name LiteLLM calls by default"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[*].Sid == ["InvokeModels", "AgentCoreWebSearchGateway"]
    error_message = "a named Pod Identity role's policy keeps its statements and adds the InvokeGateway grant"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.irsa["litellm"].policy).Statement[*].Sid == ["InvokeModels", "AgentCoreWebSearchGateway"]
    error_message = "a named IRSA role's policy keeps its statements and adds the InvokeGateway grant"
  }
}

run "grants_built_in_intent_role" {
  command = plan

  variables {
    bedrock_enabled                         = true
    agentcore_web_search_enabled            = true
    agentcore_web_search_pod_identity_roles = ["intent"]
  }

  assert {
    condition     = contains(jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[*].Sid, "AgentCoreWebSearchGateway") && !contains(jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[*].Sid, "AgentCoreWebSearchGateway")
    error_message = "the intent role created by bedrock_enabled can be named as a caller, and unnamed roles get no grant"
  }
}

run "rejects_intent_without_bedrock_enabled" {
  command = plan

  variables {
    agentcore_web_search_enabled            = true
    agentcore_web_search_pod_identity_roles = ["intent"]
  }

  expect_failures = [var.agentcore_web_search_pod_identity_roles]
}

run "rejects_unknown_pod_identity_role" {
  command = plan

  variables {
    agentcore_web_search_enabled            = true
    agentcore_web_search_pod_identity_roles = ["missing"]
  }

  expect_failures = [var.agentcore_web_search_pod_identity_roles]
}

run "rejects_externally_managed_pod_identity_role" {
  command = plan

  variables {
    agentcore_web_search_enabled            = true
    agentcore_web_search_pod_identity_roles = ["external"]
  }

  expect_failures = [var.agentcore_web_search_pod_identity_roles]
}

run "rejects_unknown_irsa_role" {
  command = plan

  variables {
    agentcore_web_search_enabled    = true
    agentcore_web_search_irsa_roles = ["missing"]
  }

  expect_failures = [var.agentcore_web_search_irsa_roles]
}

run "rejects_reserved_sid_on_pod_identity_role" {
  command = plan

  variables {
    agentcore_web_search_enabled            = true
    agentcore_web_search_pod_identity_roles = ["litellm"]
    pod_identity_roles = {
      litellm = {
        namespace       = "litellm"
        service_account = "litellm"
        policy_statements = [
          { sid = "AgentCoreWebSearchGateway", actions = ["bedrock:InvokeModel"], resources = ["*"] },
        ]
      }
    }
  }

  expect_failures = [var.agentcore_web_search_pod_identity_roles]
}

run "rejects_reserved_sid_on_irsa_role" {
  command = plan

  variables {
    agentcore_web_search_enabled    = true
    agentcore_web_search_irsa_roles = ["litellm"]
    irsa_roles = {
      litellm = {
        namespace_pattern = "default"
        service_account   = "litellm"
        policy_statements = [
          { sid = "AgentCoreWebSearchGateway", actions = ["bedrock:InvokeModel"], resources = ["*"] },
        ]
      }
    }
  }

  expect_failures = [var.agentcore_web_search_irsa_roles]
}

run "rejects_roles_named_while_disabled" {
  command = plan

  variables {
    agentcore_web_search_pod_identity_roles = ["litellm"]
    agentcore_web_search_irsa_roles         = ["litellm"]
  }

  expect_failures = [
    var.agentcore_web_search_pod_identity_roles,
    var.agentcore_web_search_irsa_roles,
  ]
}
