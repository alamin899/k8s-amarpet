#!/usr/bin/env bash
# Applies the customer site. Uses the current kubectl context: check
# `kubectl config current-context`. The image tag k8s-standalone must be in
# the registry first, and `regcred` must exist in the namespace
# (../amarpet-backend-k8s-production/regcred.sh creates it).
set -e
cd "$(dirname "$0")"

NAMESPACE="amarpet"

kubectl apply -f ../namespace.yaml

kubectl apply -f secret.yaml
kubectl apply -f configmap.yaml
kubectl apply -f deployment.yaml
kubectl apply -f service.yaml
kubectl apply -f hpa.yaml

kubectl -n "${NAMESPACE}" rollout restart deployment/amarpet-customer-production
kubectl -n "${NAMESPACE}" rollout status deployment/amarpet-customer-production --timeout=180s

kubectl -n "${NAMESPACE}" get pods,svc,hpa,configmap
