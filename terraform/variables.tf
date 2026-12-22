variable "artifact_bucket" {
  description = "Name of the release bucket the bootstrap stack created. It contains the account ID, so CI passes it from the ARTIFACT_BUCKET secret."
  type        = string
}

variable "cloudflare_ipv4_cidrs" {
  description = "Cloudflare's published IPv4 ranges, the only sources allowed to reach port 443. The reviewed copy is in cloudflare.auto.tfvars."
  type        = set(string)
}

variable "repo_url" {
  description = "Git repository the host converges from. CI passes the URL of the repository the workflow runs in. It must be readable without credentials."
  type        = string
  default     = "https://github.com/mcman2017/aws-infra.git"
}

variable "repo_branch" {
  description = "Branch the host converges from. Whoever can push to this branch controls the host."
  type        = string
  default     = "main"
}
