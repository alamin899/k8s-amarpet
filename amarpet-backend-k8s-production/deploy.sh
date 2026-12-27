#!/usr/bin/env bash
# Applies the backend: secret, configmap, web + queue + scheduler.
# Uses the current kubectl context: check `kubectl config current-context`.
# The image tag k8s-fpm must be in the registry first.
set -e
cd "$(dirname "$0")"

NAMESPACE="amarpet"

kubectl apply -f ../namespace.yaml

# Registry pull secret: same registry login as RoboDoc, namespace amarpet.
./regcred.sh

kubectl apply -f secret.yaml
kubectl apply -f configmap.yaml
kubectl apply -f nginx-configmap.yaml
kubectl apply -f deployment.yaml
kubectl apply -f service.yaml
kubectl apply -f hpa.yaml

# Queue worker + scheduler in their own pods (same image, different args).
kubectl apply -f deployment-queue.yaml
kubectl apply -f hpa-queue.yaml
kubectl apply -f deployment-scheduler.yaml

# Restart so the pods pick up a changed ConfigMap/Secret or a re-pushed image.
for d in amarpet-backend-production amarpet-backend-queue-production amarpet-backend-scheduler-production; do
  kubectl -n "${NAMESPACE}" rollout restart "deployment/${d}"
done
for d in amarpet-backend-production amarpet-backend-queue-production amarpet-backend-scheduler-production; do
  kubectl -n "${NAMESPACE}" rollout status "deployment/${d}" --timeout=180s
done

kubectl -n "${NAMESPACE}" get pods,svc,hpa,configmap
