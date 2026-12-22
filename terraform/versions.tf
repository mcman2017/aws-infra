terraform {
  required_version = "~> 1.17.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }
  }

  # State lives in the bucket the bootstrap stack created. The bucket name
  # contains the account ID, so it is not written here: CI passes it at init
  # time from a secret (-backend-config="bucket=...").
  #
  # use_lockfile is S3's own conditional write. The lock is an object next to
  # the state, so there is no DynamoDB table to create, pay for or explain.
  backend "s3" {
    key          = "theclamlife/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
