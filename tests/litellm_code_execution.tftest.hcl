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
# The policy embeds the bucket and key ARNs, so they must be known at plan.
override_resource {
  target          = aws_s3_bucket.storage
  override_during = plan
  values = {
    arn = "arn:aws:s3:::test-dev-storage"
  }
}
override_resource {
  target          = aws_kms_key.s3_storage
  override_during = plan
  values = {
    arn = "test-storage-kms-key-arn"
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
      namespace       = "default"
      service_account = "litellm"
      policy_statements = [
        { sid = "BedrockInvoke", actions = ["bedrock:InvokeModel"], resources = ["*"] },
      ]
    }
  }
}

run "off_by_default" {
  command = plan

  assert {
    condition     = [for s in jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement : s.Sid] == ["BedrockInvoke"]
    error_message = "the litellm policy must not change when litellm_code_execution_enabled is false"
  }

  assert {
    condition     = output.litellm_code_execution_s3_bucket_name == null
    error_message = "the AWS_S3_BUCKET_NAME output must be null when off"
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[*].id == tolist(["intelligent-tiering"])
    error_message = "the storage lifecycle must keep only its existing rule by default"
  }
}

run "adds_statements_to_litellm" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
  }

  assert {
    condition = [for s in jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement : s.Sid] == [
      "BedrockInvoke", "PlatformLiteLLMCodeInterpreter", "PlatformLiteLLMCodeExecutionFiles", "PlatformLiteLLMCodeExecutionList",
    ]
    error_message = "the code execution statements must follow the caller's, with no KMS statement on an AES256 bucket"
  }

  assert {
    condition = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[1].Action == [
      "bedrock-agentcore:StartCodeInterpreterSession", "bedrock-agentcore:InvokeCodeInterpreter",
      "bedrock-agentcore:StopCodeInterpreterSession", "bedrock-agentcore:GetCodeInterpreterSession",
    ]
    error_message = "code execution needs Start/Invoke/Stop/GetCodeInterpreterSession"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[1].Resource == ["arn:aws:bedrock-agentcore:us-east-1:aws:code-interpreter/aws.codeinterpreter.v1"]
    error_message = "the code interpreter grant is scoped to the AWS-managed interpreter in var.region"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[2].Action == ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    error_message = "the gateway reads, writes and deletes its files"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[2].Resource == ["arn:aws:s3:::test-dev-storage/litellm-gateway/*"]
    error_message = "object access is scoped to litellm-gateway/ in the general storage bucket"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[3].Resource == ["arn:aws:s3:::test-dev-storage"]
    error_message = "ListBucket is granted on the general storage bucket"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[3].Condition == { StringLike = { "s3:prefix" = ["litellm-gateway/*"] } }
    error_message = "ListBucket is limited to the litellm-gateway/ prefix"
  }

  assert {
    condition     = output.litellm_code_execution_s3_bucket_name == "test-dev-storage/litellm-gateway"
    error_message = "the AWS_S3_BUCKET_NAME output is <bucket>/litellm-gateway"
  }
}

run "adds_kms_on_kms_bucket" {
  command = plan

  variables {
    litellm_code_execution_enabled  = true
    storage_general_encryption_type = "aws:kms"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[4].Sid == "PlatformLiteLLMCodeExecutionKMS"
    error_message = "a KMS bucket needs the KMS statement"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[4].Action == ["kms:GenerateDataKey", "kms:Decrypt"]
    error_message = "the KMS statement grants only GenerateDataKey and Decrypt"
  }

  assert {
    condition     = jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement[4].Resource == ["test-storage-kms-key-arn"]
    error_message = "the KMS statement is scoped to the storage bucket key"
  }
}

run "leaves_external_role_alone" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    pod_identity_roles = {
      litellm = {
        namespace       = "default"
        service_account = "litellm"
        role_arn        = "arn:aws:iam::000000000000:role/litellm"
      }
    }
  }

  assert {
    condition     = length(aws_iam_policy.pod_identity) == 0
    error_message = "a litellm entry with role_arn must not get a module-managed policy"
  }

  assert {
    condition     = aws_eks_pod_identity_association.pod_identity["litellm"].role_arn == "arn:aws:iam::000000000000:role/litellm"
    error_message = "the caller's role_arn must be kept"
  }

  assert {
    condition     = output.litellm_code_execution_s3_bucket_name == "test-dev-storage/litellm-gateway"
    error_message = "the output is still set, for the caller's own role"
  }
}

run "expires_litellm_gateway_prefix" {
  command = plan

  variables {
    litellm_code_execution_enabled         = true
    litellm_code_execution_expiration_days = 7
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[*].id == tolist(["intelligent-tiering", "litellm-gateway-expiration", "litellm-gateway-delete-markers"])
    error_message = "the expiry adds two rules to the existing lifecycle configuration"
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[1].filter[0].prefix == "litellm-gateway/" && aws_s3_bucket_lifecycle_configuration.storage[0].rule[2].filter[0].prefix == "litellm-gateway/"
    error_message = "both expiry rules are scoped to litellm-gateway/"
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[1].expiration[0].days == 7 && aws_s3_bucket_lifecycle_configuration.storage[0].rule[1].noncurrent_version_expiration[0].noncurrent_days == 1
    error_message = "current versions expire after the given days and noncurrent versions one day later"
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[2].expiration[0].expired_object_delete_marker == true
    error_message = "expired delete markers are removed"
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[1].abort_incomplete_multipart_upload[0].days_after_initiation == 7
    error_message = "failed multipart uploads under litellm-gateway/ are aborted"
  }
}

run "expires_without_storage_lifecycle" {
  command = plan

  variables {
    litellm_code_execution_enabled         = true
    litellm_code_execution_expiration_days = 7
    storage_general_lifecycle_enabled      = false
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.storage[0].rule[*].id == tolist(["litellm-gateway-expiration", "litellm-gateway-delete-markers"])
    error_message = "the expiry works when the bucket-wide lifecycle is off"
  }
}

run "adds_statements_to_irsa_litellm" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    pod_identity_roles             = {}
    irsa_roles = {
      litellm = {
        namespace_pattern = "core"
        service_account   = "litellm"
        policy_statements = [
          { sid = "BedrockInvoke", actions = ["bedrock:InvokeModel"], resources = ["*"] },
        ]
      }
    }
  }

  assert {
    condition = [for s in jsondecode(aws_iam_policy.irsa["litellm"].policy).Statement : s.Sid] == [
      "BedrockInvoke", "PlatformLiteLLMCodeInterpreter", "PlatformLiteLLMCodeExecutionFiles", "PlatformLiteLLMCodeExecutionList",
    ]
    error_message = "an IRSA litellm entry must get the same code execution statements after the caller's"
  }
}

run "leaves_other_irsa_entries_alone" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    irsa_roles = {
      intent = {
        namespace_pattern = "core"
        service_account   = "intent"
        policy_statements = [
          { sid = "BedrockInvoke", actions = ["bedrock:InvokeModel"], resources = ["*"] },
        ]
      }
    }
  }

  assert {
    condition     = [for s in jsondecode(aws_iam_policy.irsa["intent"].policy).Statement : s.Sid] == ["BedrockInvoke"]
    error_message = "only the litellm entry gets the code execution statements"
  }
}

run "rejects_without_general_storage" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    storage_general_enabled        = false
  }

  expect_failures = [var.litellm_code_execution_enabled]
}

run "rejects_without_litellm_entry" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    pod_identity_roles             = {}
  }

  expect_failures = [var.litellm_code_execution_enabled]
}

run "rejects_builtin_sid_in_litellm" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    pod_identity_roles = {
      litellm = {
        namespace         = "default"
        service_account   = "litellm"
        policy_statements = [{ sid = "PlatformLiteLLMCodeExecutionKMS", actions = ["s3:GetObject"], resources = ["arn:aws:s3:::b/*"] }]
      }
    }
  }

  expect_failures = [var.litellm_code_execution_enabled]
}

run "rejects_builtin_sid_in_irsa_litellm" {
  command = plan

  variables {
    litellm_code_execution_enabled = true
    pod_identity_roles             = {}
    irsa_roles = {
      litellm = {
        namespace_pattern = "core"
        service_account   = "litellm"
        policy_statements = [{ sid = "PlatformLiteLLMCodeInterpreter", actions = ["s3:GetObject"], resources = ["arn:aws:s3:::b/*"] }]
      }
    }
  }

  expect_failures = [var.litellm_code_execution_enabled]
}

run "grants_to_bedrock_intent_pod_identity_role" {
  command = plan

  variables {
    litellm_code_execution_enabled            = true
    bedrock_enabled                           = true
    litellm_code_execution_pod_identity_roles = ["intent"]
  }

  assert {
    condition     = [for s in jsondecode(aws_iam_policy.pod_identity["intent"].policy).Statement : s.Sid if startswith(s.Sid, "PlatformLiteLLM")] == ["PlatformLiteLLMCodeInterpreter", "PlatformLiteLLMCodeExecutionFiles", "PlatformLiteLLMCodeExecutionList"]
    error_message = "a gateway that reuses Intent's role gets the code execution statements on the intent role"
  }

  assert {
    condition     = [for s in jsondecode(aws_iam_policy.pod_identity["litellm"].policy).Statement : s.Sid] == ["BedrockInvoke"]
    error_message = "an explicit list replaces the litellm default"
  }
}

run "grants_to_irsa_intent_role" {
  command = plan

  variables {
    litellm_code_execution_enabled    = true
    pod_identity_roles                = {}
    litellm_code_execution_irsa_roles = ["intent"]
    irsa_roles = {
      intent = {
        namespace_pattern = "core"
        service_account   = "intent"
        policy_statements = [
          { sid = "BedrockInvoke", actions = ["bedrock:InvokeModel"], resources = ["*"] },
        ]
      }
    }
  }

  assert {
    condition = [for s in jsondecode(aws_iam_policy.irsa["intent"].policy).Statement : s.Sid] == [
      "BedrockInvoke", "PlatformLiteLLMCodeInterpreter", "PlatformLiteLLMCodeExecutionFiles", "PlatformLiteLLMCodeExecutionList",
    ]
    error_message = "an IRSA intent role gets the code execution statements when named"
  }
}

run "rejects_unknown_pod_identity_role" {
  command = plan

  variables {
    litellm_code_execution_enabled            = true
    litellm_code_execution_pod_identity_roles = ["missing"]
  }

  expect_failures = [var.litellm_code_execution_pod_identity_roles]
}

run "rejects_unknown_irsa_role" {
  command = plan

  variables {
    litellm_code_execution_enabled    = true
    litellm_code_execution_irsa_roles = ["missing"]
  }

  expect_failures = [var.litellm_code_execution_irsa_roles]
}

run "rejects_builtin_sid_in_named_irsa_role" {
  command = plan

  variables {
    litellm_code_execution_enabled    = true
    litellm_code_execution_irsa_roles = ["intent"]
    irsa_roles = {
      intent = {
        namespace_pattern = "core"
        service_account   = "intent"
        policy_statements = [
          { sid = "PlatformLiteLLMCodeInterpreter", actions = ["bedrock:InvokeModel"], resources = ["*"] },
        ]
      }
    }
  }

  expect_failures = [var.litellm_code_execution_irsa_roles]
}

run "rejects_role_list_when_off" {
  command = plan

  variables {
    litellm_code_execution_irsa_roles = []
  }

  expect_failures = [var.litellm_code_execution_enabled]
}

run "rejects_expiry_when_off" {
  command = plan

  variables {
    litellm_code_execution_expiration_days = 7
  }

  expect_failures = [var.litellm_code_execution_expiration_days]
}
