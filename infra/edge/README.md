# Regional public edge

This standalone Terraform root associates one AWS WAF web ACL with the public Application Load Balancer that serves PLUG. It does not create a load balancer or modify the database stack. Keep staging and production in separate state and accounts. No resources have been deployed.

Use a directly internet-facing ALB with HTTPS and restrict the origin security group to that ALB. The rate rule counts source IPs. A shared proxy or CDN in front would collapse many users into one bucket. Revisit placement before adding a proxy. Application limits still apply to accounts and individual routes.

Supply the environment, load balancer ARN and an explicit five-minute IP ceiling based on observed traffic. Exceeding it returns 429 with Retry-After of 300 seconds. This edge response has no application request ID. IP reputation, common and known bad input rule groups retain managed actions except the common body-size rule, which only counts. The API enforces its own 16 KiB limit. Metrics are enabled and sampling is disabled to keep submitted content out of samples.

## Verification

Run these commands inside this directory. The tests plan with a mock provider.

```sh
terraform init -backend=false
terraform fmt -check
terraform validate
terraform test
```

Before rollout, review state storage, cost, the existing ALB association and the plan. Exercise staging with synthetic sign-in, webhooks, admin actions and valid payloads above 8 KiB. Confirm 429 and recovery in a controlled staging test, check metrics and confirm that direct origin traffic is denied. Review false positives before production. Restore the previous ACL association if valid requests are blocked.
