# Plans aws_eks_addon.ebs_csi_driver.configuration_values against mocked providers:
# the csi-snapshotter sidecar follows ebs_csi_snapshotter_enabled.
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

run "snapshotter_off_by_default" {
  command = plan

  assert {
    condition     = jsondecode(aws_eks_addon.ebs_csi_driver.configuration_values).sidecars.snapshotter.forceEnable == false
    error_message = "csi-snapshotter must be off unless ebs_csi_snapshotter_enabled is set"
  }
}

run "snapshotter_on_when_enabled" {
  command = plan
  variables {
    ebs_csi_snapshotter_enabled = true
  }

  assert {
    condition     = jsondecode(aws_eks_addon.ebs_csi_driver.configuration_values).sidecars.snapshotter.forceEnable == true
    error_message = "ebs_csi_snapshotter_enabled = true must turn csi-snapshotter on"
  }
}
