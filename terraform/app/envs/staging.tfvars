environment          = "staging"
instance_type        = "t3.micro"
architecture         = "x86_64"
log_level            = "debug"
log_retention_days   = 7
container_memory     = "256m"
enable_auto_recovery = false
# Restrict staging to known IPs in real life, e.g. ["203.0.113.10/32"]
allowed_ingress_cidrs = ["0.0.0.0/0"]
