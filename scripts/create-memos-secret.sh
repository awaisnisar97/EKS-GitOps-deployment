#!/usr/bin/env bash
set -euo pipefail

# Read the database address from Terraform.
ADDRESS=$(terraform -chdir=infrastructure output -raw rds_address)

# Make special password characters safe for the connection string.
PASSWORD=$(printf '%s' "$DB_PASS_PASSWORD" | jq -sRr @uri)

# Create the namespace if needed.
kubectl create namespace memos --dry-run=client -o yaml |
  kubectl apply -f -

# Create or update the Secret that Memos already expects.
kubectl create secret generic memos-db \
  --namespace memos \
  --from-literal="dsn=postgresql://$DB_PASS_USERNAME:$PASSWORD@$ADDRESS:5432/mydb?sslmode=require" \
  --dry-run=client -o yaml |
  kubectl apply -f -