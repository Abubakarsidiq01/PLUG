mock_provider "aws" {}

variables {
  environment               = "staging"
  load_balancer_arn         = "arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/app/plug-test/0123456789abcdef"
  requests_per_five_minutes = 600
}

run "regional_edge" {
  command = plan
  assert {
    condition = (
      aws_wafv2_web_acl_association.edge.resource_arn == var.load_balancer_arn &&
      aws_wafv2_web_acl.edge.scope == "REGIONAL" &&
      !aws_wafv2_web_acl.edge.visibility_config[0].sampled_requests_enabled &&
      length(aws_wafv2_web_acl.edge.rule) == 4 &&
      alltrue([for r in aws_wafv2_web_acl.edge.rule : !r.visibility_config[0].sampled_requests_enabled])
    )
    error_message = "The public ALB needs all four controls with request sampling disabled."
  }
  assert {
    condition = one([for r in aws_wafv2_web_acl.edge.rule :
      r.action[0].block[0].custom_response[0].response_code == 429 &&
      r.statement[0].rate_based_statement[0].limit == 600
    if r.name == "SourceRateLimit"])
    error_message = "Enforce the configured rate limit with a controlled 429."
  }
}

run "invalid_input" {
  command = plan
  variables {
    load_balancer_arn         = "invalid"
    requests_per_five_minutes = 0
  }
  expect_failures = [var.load_balancer_arn, var.requests_per_five_minutes]
}
