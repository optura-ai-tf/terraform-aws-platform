# Plans the built-in `core/intent` Bedrock role (bedrock_enabled) against
# mocked providers: created when absent, added to a caller's `intent` entry,
# left alone when that entry binds its own role_arn, absent by default, and
# rejected at plan when it would collide with a caller's core/intent binding or Sid.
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
}

run "off_by_default" {
  command = plan

  assert {
    condition     = length(aws_iam_policy.pod_identity) == 0
    error_message = "no Pod Identity policy may be created when bedrock_enabled is false and pod_identity_roles is empty"
  }
}

run "creates_intent_role" {
  command = plan

  variables {
    bedrock_enabled = true
  }

  assert {
    condition     = aws_eks_pod_identity_association.pod_identity["intent"].namespace == "core" && aws_eks_pod_identity_association.pod_identity["intent"].service_account == "intent"
    error_message = "the built-in role must bind core/intent"
  }

  assert {
    condition = [for s in jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement : s.Sid] == [
      "PlatformBedrockInvoke", "PlatformBedrockMarketplace", "PlatformAgentCoreWebSearch", "PlatformAgentCoreCodeInterpreter",
    ]
    error_message = "the built-in role must carry the Bedrock, Marketplace and AgentCore statements"
  }

  assert {
    condition = jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[3].Action == [
      "bedrock-agentcore:StartCodeInterpreterSession", "bedrock-agentcore:InvokeCodeInterpreter", "bedrock-agentcore:StopCodeInterpreterSession",
    ]
    error_message = "code execution needs Start/Invoke/StopCodeInterpreterSession"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[2].Action == ["bedrock-agentcore:InvokeWebSearch"]
    error_message = "web search needs bedrock-agentcore:InvokeWebSearch"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[2].Resource == ["arn:aws:bedrock-agentcore:*:aws:tool/web-search*"]
    error_message = "web search is scoped to the AWS-managed web search tool"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[1].Action == ["aws-marketplace:ViewSubscriptions", "aws-marketplace:Subscribe"]
    error_message = "the Marketplace statement must not grant Unsubscribe"
  }

  assert {
    condition     = contains(jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[0].Resource, "arn:aws:bedrock:*:000000000000:application-inference-profile/*")
    error_message = "invoke must cover this account's application inference profiles"
  }

  assert {
    condition     = contains(jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement[3].Resource, "arn:aws:bedrock-agentcore:*:000000000000:code-interpreter-custom/*")
    error_message = "custom code interpreters use the code-interpreter-custom ARN segment"
  }
}

run "adds_to_caller_intent_entry" {
  command = plan

  variables {
    bedrock_enabled = true
    pod_identity_roles = {
      intent = {
        namespace         = "intent"
        service_account   = "intent"
        policy_statements = [{ sid = "AppStorage", actions = ["s3:GetObject"], resources = ["arn:aws:s3:::b/*"] }]
      }
    }
  }

  assert {
    condition     = aws_eks_pod_identity_association.pod_identity["intent"].namespace == "intent"
    error_message = "the caller's namespace must be kept"
  }

  assert {
    condition = [for s in jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement : s.Sid] == [
      "AppStorage", "PlatformBedrockInvoke", "PlatformBedrockMarketplace", "PlatformAgentCoreWebSearch", "PlatformAgentCoreCodeInterpreter",
    ]
    error_message = "the built-in statements must follow the caller's statements"
  }
}

run "leaves_external_role_alone" {
  command = plan

  variables {
    bedrock_enabled = true
    pod_identity_roles = {
      intent = {
        namespace       = "core"
        service_account = "intent"
        role_arn        = "arn:aws:iam::000000000000:role/intent"
      }
    }
  }

  assert {
    condition     = length(aws_iam_policy.pod_identity) == 0
    error_message = "an intent entry with role_arn must not get a module-managed policy"
  }

  assert {
    condition     = aws_eks_pod_identity_association.pod_identity["intent"].role_arn == "arn:aws:iam::000000000000:role/intent"
    error_message = "the caller's role_arn must be kept"
  }
}

run "rejects_core_intent_under_other_key" {
  command = plan

  variables {
    bedrock_enabled = true
    pod_identity_roles = {
      core-intent = {
        namespace         = "core"
        service_account   = "intent"
        policy_statements = [{ sid = "AppStorage", actions = ["s3:GetObject"], resources = ["arn:aws:s3:::b/*"] }]
      }
    }
  }

  expect_failures = [var.bedrock_enabled]
}

run "rejects_builtin_sid_in_caller_intent" {
  command = plan

  variables {
    bedrock_enabled = true
    pod_identity_roles = {
      intent = {
        namespace         = "core"
        service_account   = "intent"
        policy_statements = [{ sid = "PlatformBedrockInvoke", actions = ["s3:GetObject"], resources = ["arn:aws:s3:::b/*"] }]
      }
    }
  }

  expect_failures = [var.bedrock_enabled]
}

run "rejects_duplicate_of_caller_intent_binding" {
  command = plan

  variables {
    bedrock_enabled = true
    pod_identity_roles = {
      intent = {
        namespace         = "core"
        service_account   = "intent"
        policy_statements = [{ sid = "AppStorage", actions = ["s3:GetObject"], resources = ["arn:aws:s3:::b/*"] }]
      }
      core-intent = {
        namespace       = "core"
        service_account = "intent"
        role_arn        = "arn:aws:iam::000000000000:role/intent"
      }
    }
  }

  expect_failures = [var.bedrock_enabled]
}
