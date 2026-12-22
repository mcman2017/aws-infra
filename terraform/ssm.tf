# The deploy interface between each site's repository and the host.
#
# A channel is a parameter that holds a commit hash. Every site in sites.yml
# has two, preview and live. That site's workflows write them; the host reads
# them and serves those releases. Terraform creates each parameter with the
# value "none" and then leaves the value alone.

resource "aws_ssm_parameter" "channel" {
  for_each = local.channels

  name           = "/theclamlife/sites/${each.key}"
  description    = "Commit the ${each.value.channel} channel of ${local.sites[each.value.site].domain} serves. Written by that site's workflows."
  type           = "String"
  insecure_value = "none"

  lifecycle {
    ignore_changes = [insecure_value]

    # A site's key becomes part of a parameter name, an S3 prefix and a
    # folder on the host. The roles in the bootstrap stack name it too.
    precondition {
      condition     = can(regex("^[a-z][a-z0-9]*$", each.value.site))
      error_message = "A site key in sites.yml must be lower-case letters and digits, starting with a letter."
    }
  }
}

# The bucket name contains the account ID. The host reads it from here so
# that it never appears in user data, which is visible in plan output.
resource "aws_ssm_parameter" "bucket" {
  name           = "/theclamlife/host/bucket"
  description    = "Bucket the host downloads every site's releases from."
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
    description   = "Fetch the releases the channel parameters name and switch each site to them."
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
