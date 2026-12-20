bucket         = "orbitops-tfstate-prod"
key            = "global/terraform.tfstate"
region         = "us-east-1"
dynamodb_table = "orbitops-tflock"
encrypt        = true
