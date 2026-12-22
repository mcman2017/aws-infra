# tflint catches what "terraform validate" cannot: values that are valid HCL
# but not valid AWS (a misspelt instance type, an unknown parameter type),
# and leftovers such as unused variables.

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
  version = "0.50.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
