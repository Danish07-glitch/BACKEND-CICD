#!/usr/bin/env bash
# One-time cluster setup: installs the AWS Load Balancer Controller, which turns
# the Ingresses (ingressClassName: alb) into one AWS Application Load Balancer.
#
# NOT run by GitHub Actions: it needs cluster-admin and IAM rights, which the
# deploy role deliberately doesn't have. Run it yourself, once per new cluster,
# from AWS CloudShell (signed in as the user that created the cluster):
#
#   bash cluster/install-aws-load-balancer-controller.sh
#
# Safe to run again: each step skips what already exists.
#
# What it does:
#   1. Tags the cluster's public subnets so the ALB can be placed in them
#   2. Creates the IAM policy and role for the controller (kept between clusters)
#   3. Makes sure the EKS Pod Identity Agent add-on is installed
#   4. Links the role to the controller's service account (Pod Identity)
#   5. Installs Helm if missing, then the controller (which also creates the
#      "alb" IngressClass)
set -euo pipefail

CLUSTER="${CLUSTER:-backend-cluster}"
REGION="${REGION:-us-east-1}"
POLICY_NAME="AWSLoadBalancerControllerIAMPolicy"
ROLE_NAME="AmazonEKSLoadBalancerControllerRole"
NAMESPACE="kube-system"
SERVICE_ACCOUNT="aws-load-balancer-controller"
POLICY_URL="https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"
echo "Account ${ACCOUNT_ID}, cluster ${CLUSTER}, region ${REGION}"

aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
VPC_ID="$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
  --query cluster.resourcesVpcConfig.vpcId --output text)"
SUBNETS="$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
  --query 'cluster.resourcesVpcConfig.subnetIds' --output text)"

echo "== 1. Tag public subnets for internet-facing load balancers"
for subnet in $SUBNETS; do
  public="$(aws ec2 describe-subnets --region "$REGION" --subnet-ids "$subnet" \
    --query 'Subnets[0].MapPublicIpOnLaunch' --output text)"
  if [ "$public" = "True" ]; then
    aws ec2 create-tags --region "$REGION" --resources "$subnet" \
      --tags Key=kubernetes.io/role/elb,Value=1
    echo "   tagged $subnet"
  else
    echo "   skipped $subnet (private)"
  fi
done

echo "== 2. IAM policy and role"
if aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
  echo "   policy exists"
else
  curl -fsSL "$POLICY_URL" -o /tmp/alb-iam-policy.json
  aws iam create-policy --policy-name "$POLICY_NAME" \
    --policy-document file:///tmp/alb-iam-policy.json >/dev/null
  echo "   policy created"
fi

if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  echo "   role exists"
else
  cat > /tmp/alb-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Service": "pods.eks.amazonaws.com" },
      "Action": ["sts:AssumeRole", "sts:TagSession"]
    }
  ]
}
EOF
  aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document file:///tmp/alb-trust.json >/dev/null
  echo "   role created"
fi
aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn "$POLICY_ARN"
ROLE_ARN="$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text)"

echo "== 3. EKS Pod Identity Agent add-on"
if aws eks describe-addon --cluster-name "$CLUSTER" --region "$REGION" \
     --addon-name eks-pod-identity-agent >/dev/null 2>&1; then
  echo "   add-on installed"
else
  aws eks create-addon --cluster-name "$CLUSTER" --region "$REGION" \
    --addon-name eks-pod-identity-agent >/dev/null
  aws eks wait addon-active --cluster-name "$CLUSTER" --region "$REGION" \
    --addon-name eks-pod-identity-agent
  echo "   add-on installed"
fi

echo "== 4. Pod Identity association"
existing="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --region "$REGION" \
  --namespace "$NAMESPACE" --service-account "$SERVICE_ACCOUNT" \
  --query 'associations[0].associationId' --output text)"
if [ "$existing" != "None" ] && [ -n "$existing" ]; then
  echo "   association exists"
else
  aws eks create-pod-identity-association --cluster-name "$CLUSTER" --region "$REGION" \
    --namespace "$NAMESPACE" --service-account "$SERVICE_ACCOUNT" \
    --role-arn "$ROLE_ARN" >/dev/null
  echo "   association created"
fi

echo "== 5. Helm and the controller"
if ! command -v helm >/dev/null 2>&1; then
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi
helm repo add eks https://aws.github.io/eks-charts >/dev/null 2>&1 || true
helm repo update eks >/dev/null

# replicaCount=1: the single t3.small fits only 11 pods (the default is 2).
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace "$NAMESPACE" \
  --set clusterName="$CLUSTER" \
  --set region="$REGION" \
  --set vpcId="$VPC_ID" \
  --set serviceAccount.create=true \
  --set serviceAccount.name="$SERVICE_ACCOUNT" \
  --set replicaCount=1 \
  --wait --timeout 5m

echo
kubectl get deploy -n "$NAMESPACE" aws-load-balancer-controller
kubectl get ingressclass
echo
echo "Done. The ALB is created within 2-3 minutes. Check with:"
echo "  kubectl get ingress"
echo "  kubectl describe ingress backend | tail -n 10"
