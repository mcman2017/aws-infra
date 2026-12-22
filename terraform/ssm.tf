# The deploy interface between the site repository and the host.
#
# A channel is a parameter that holds a commit hash. The site workflows write
# the parameter; the host reads it and serves that release. Terraform creates
# the parameters with the value "none" and then leaves the value alone.

resource "aws_ssm_parameter" "channel" {
  for_each = toset(["preview", "live"])

  name           = "/theclamlife/site/${each.key}"
  description    = "Commit the ${each.key} channel serves. Written by the site repository's workflows."
  type           = "String"
  insecure_value = "none"

  lifecycle {
    ignore_changes = [insecure_value]
  }
}

# The bucket name contains the account ID. The host reads it from here so
# that it never appears in user data, which is visible in plan output.
resource "aws_ssm_parameter" "bucket" {
  name           = "/theclamlife/site/bucket"
  description    = "Bucket the host downloads site releases from."
  type           = "String"
  insecure_value = var.artifact_bucket
}

# Run Command documents. Neither takes parameters: a caller can start them
# but cannot choose what they run. The scripts themselves come from Git
# (ansible/roles/site and ansible/roles/converge).

resource "aws_ssm_document" "site_sync" {
  name            = "theclamlife-site-sync"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Fetch the releases the channel parameters name and switch the site to them."
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "siteSync"
        inputs = {
          timeoutSeconds = "300"
          runCommand     = ["/usr/local/bin/site-sync"]
        }
      },
    ]
  })
}

resource "aws_ssm_document" "converge" {
  name            = "theclamlife-converge"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Apply the main branch of the infrastructure repository to the host now."
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "converge"
        inputs = {
          timeoutSeconds = "1500"
          runCommand     = ["/usr/local/sbin/converge"]
        }
      },
    ]
  })
}
