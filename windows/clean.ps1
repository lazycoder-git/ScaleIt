# clean.ps1 - AWS Complete Cleanup Script (PowerShell for Windows)
# Converted from clean.sh

$ErrorActionPreference = 'Stop'

$REGION = "ap-south-1"

Write-Host "============================================================"
Write-Host "        AWS COMPLETE CLEANUP - $REGION"
Write-Host "============================================================"
Write-Host ""
Write-Host "WARNING: This will DELETE AWS resources in $REGION."
Write-Host "EC2, EKS, ECR, EBS, Load Balancers, NAT Gateways,"
Write-Host "Elastic IPs, non-default VPCs, and S3 bucket(s) specified."
Write-Host ""

$CONFIRM = Read-Host "Type DELETE to continue"

if ($CONFIRM -ne "DELETE") {
    Write-Host "Cleanup cancelled."
    exit 1
}

Write-Host ""
Write-Host "Checking AWS account..."
aws sts get-caller-identity
Write-Host ""

# ============================================================
# 1. DELETE EKS CLUSTERS
# ============================================================

Write-Host "============================================================"
Write-Host "1. Deleting EKS clusters"
Write-Host "============================================================"

$CLUSTERS_RAW = try {
    aws eks list-clusters --region $REGION --query 'clusters[]' --output text 2>$null
} catch { $null }

$CLUSTERS = ($CLUSTERS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($CLUSTERS) {
    foreach ($CLUSTER in $CLUSTERS) {
        Write-Host "Deleting EKS cluster: $CLUSTER"
        try {
            eksctl delete cluster --name $CLUSTER --region $REGION --wait
        } catch {
            Write-Host "Warning: Failed to delete cluster $CLUSTER - $($_.Exception.Message)"
        }
    }
} else {
    Write-Host "No EKS clusters found."
}


# ============================================================
# 2. DELETE ACTIVE CLOUDFORMATION STACKS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "2. Deleting CloudFormation stacks"
Write-Host "============================================================"

$STACKS_RAW = try {
    aws cloudformation list-stacks `
        --region $REGION `
        --query 'StackSummaries[?StackStatus!=`DELETE_COMPLETE` && StackStatus!=`DELETE_IN_PROGRESS`].StackName' `
        --output text 2>$null
} catch { $null }

$STACKS = ($STACKS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($STACKS) {
    foreach ($STACK in $STACKS) {
        Write-Host "Deleting CloudFormation stack: $STACK"
        try {
            aws cloudformation delete-stack --region $REGION --stack-name $STACK
        } catch {
            Write-Host "Warning: Failed to delete stack $STACK - $($_.Exception.Message)"
        }
    }
    Write-Host "Waiting for CloudFormation deletion..."
    Start-Sleep -Seconds 30
} else {
    Write-Host "No active CloudFormation stacks found."
}


# ============================================================
# 3. TERMINATE ALL EC2 INSTANCES
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "3. Terminating EC2 instances"
Write-Host "============================================================"

$INSTANCE_IDS_RAW = try {
    aws ec2 describe-instances `
        --region $REGION `
        --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" `
        --query 'Reservations[].Instances[].InstanceId' `
        --output text 2>$null
} catch { $null }

$INSTANCE_IDS = ($INSTANCE_IDS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($INSTANCE_IDS) {
    Write-Host "Instances to terminate:"
    Write-Host ($INSTANCE_IDS -join ' ')

    try {
        aws ec2 terminate-instances --region $REGION --instance-ids $INSTANCE_IDS
    } catch {
        Write-Host "Warning: Failed to terminate instances - $($_.Exception.Message)"
    }

    Write-Host "Waiting for EC2 termination..."
    try {
        aws ec2 wait instance-terminated --region $REGION --instance-ids $INSTANCE_IDS
    } catch {
        Write-Host "Warning: Wait for instance termination failed - $($_.Exception.Message)"
    }
} else {
    Write-Host "No EC2 instances found."
}


# ============================================================
# 4. DELETE ECR REPOSITORIES
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "4. Deleting ECR repositories"
Write-Host "============================================================"

$REPOS_RAW = try {
    aws ecr describe-repositories `
        --region $REGION `
        --query 'repositories[].repositoryName' `
        --output text 2>$null
} catch { $null }

$REPOS = ($REPOS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($REPOS) {
    foreach ($REPO in $REPOS) {
        Write-Host "Deleting ECR repository: $REPO"
        try {
            aws ecr delete-repository --region $REGION --repository-name $REPO --force
        } catch {
            Write-Host "Warning: Failed to delete ECR repo $REPO - $($_.Exception.Message)"
        }
    }
} else {
    Write-Host "No ECR repositories found."
}


# ============================================================
# 5. DELETE APPLICATION / NETWORK LOAD BALANCERS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "5. Deleting Application/Network Load Balancers"
Write-Host "============================================================"

$LB_ARNS_RAW = try {
    aws elbv2 describe-load-balancers `
        --region $REGION `
        --query 'LoadBalancers[].LoadBalancerArn' `
        --output text 2>$null
} catch { $null }

$LB_ARNS = ($LB_ARNS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($LB_ARNS) {
    foreach ($ARN in $LB_ARNS) {
        Write-Host "Deleting Load Balancer: $ARN"
        try {
            aws elbv2 delete-load-balancer --region $REGION --load-balancer-arn $ARN
        } catch {
            Write-Host "Warning: Failed to delete LB $ARN - $($_.Exception.Message)"
        }
    }
} else {
    Write-Host "No ALB/NLB found."
}


# ============================================================
# 6. DELETE CLASSIC LOAD BALANCERS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "6. Deleting Classic Load Balancers"
Write-Host "============================================================"

$CLASSIC_LBS_RAW = try {
    aws elb describe-load-balancers `
        --region $REGION `
        --query 'LoadBalancerDescriptions[].LoadBalancerName' `
        --output text 2>$null
} catch { $null }

$CLASSIC_LBS = ($CLASSIC_LBS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($CLASSIC_LBS) {
    foreach ($LB in $CLASSIC_LBS) {
        Write-Host "Deleting Classic ELB: $LB"
        try {
            aws elb delete-load-balancer --region $REGION --load-balancer-name $LB
        } catch {
            Write-Host "Warning: Failed to delete Classic ELB $LB - $($_.Exception.Message)"
        }
    }
} else {
    Write-Host "No Classic Load Balancers found."
}


# ============================================================
# 7. DELETE NAT GATEWAYS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "7. Deleting NAT Gateways"
Write-Host "============================================================"

$NATS_RAW = try {
    aws ec2 describe-nat-gateways `
        --region $REGION `
        --filter "Name=state,Values=available,pending" `
        --query 'NatGateways[].NatGatewayId' `
        --output text 2>$null
} catch { $null }

$NATS = ($NATS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($NATS) {
    foreach ($NAT in $NATS) {
        Write-Host "Deleting NAT Gateway: $NAT"
        try {
            aws ec2 delete-nat-gateway --region $REGION --nat-gateway-id $NAT
        } catch {
            Write-Host "Warning: Failed to delete NAT Gateway $NAT - $($_.Exception.Message)"
        }
    }
    Write-Host "Waiting for NAT Gateway deletion..."
    Start-Sleep -Seconds 60
} else {
    Write-Host "No NAT Gateways found."
}


# ============================================================
# 8. RELEASE ELASTIC IPs
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "8. Releasing Elastic IPs"
Write-Host "============================================================"

$ALLOCATIONS_RAW = try {
    aws ec2 describe-addresses `
        --region $REGION `
        --query 'Addresses[].AllocationId' `
        --output text 2>$null
} catch { $null }

$ALLOCATIONS = ($ALLOCATIONS_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($ALLOCATIONS) {
    foreach ($ALLOCATION in $ALLOCATIONS) {
        Write-Host "Releasing Elastic IP: $ALLOCATION"
        try {
            aws ec2 release-address --region $REGION --allocation-id $ALLOCATION
        } catch {
            Write-Host "Warning: Failed to release EIP $ALLOCATION - $($_.Exception.Message)"
        }
    }
} else {
    Write-Host "No Elastic IPs found."
}


# ============================================================
# 9. DELETE UNATTACHED EBS VOLUMES
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "9. Deleting unattached EBS volumes"
Write-Host "============================================================"

$VOLUMES_RAW = try {
    aws ec2 describe-volumes `
        --region $REGION `
        --filters "Name=status,Values=available" `
        --query 'Volumes[].VolumeId' `
        --output text 2>$null
} catch { $null }

$VOLUMES = ($VOLUMES_RAW -split '\s+') | Where-Object { $_ -ne '' }

if ($VOLUMES) {
    foreach ($VOLUME in $VOLUMES) {
        Write-Host "Deleting EBS volume: $VOLUME"
        try {
            aws ec2 delete-volume --region $REGION --volume-id $VOLUME
        } catch {
            Write-Host "Warning: Failed to delete volume $VOLUME - $($_.Exception.Message)"
        }
    }
} else {
    Write-Host "No unattached EBS volumes found."
}


# ============================================================
# 10. DELETE SPECIFIC S3 BUCKET
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "10. Deleting S3 bucket"
Write-Host "============================================================"

$BUCKET = "cloudops-storage-217266131527"

$bucketExists = $false
try {
    aws s3api head-bucket --bucket $BUCKET 2>$null
    $bucketExists = $true
} catch {
    $bucketExists = $false
}

if ($bucketExists) {
    Write-Host "Deleting S3 bucket: $BUCKET"
    try {
        aws s3 rb "s3://$BUCKET" --force
    } catch {
        Write-Host "Warning: Failed to delete S3 bucket $BUCKET - $($_.Exception.Message)"
    }
} else {
    Write-Host "Bucket not found: $BUCKET"
}


# ============================================================
# 11. DELETE NON-DEFAULT VPCs
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "11. Cleaning non-default VPCs"
Write-Host "============================================================"

$VPCS_RAW = try {
    aws ec2 describe-vpcs `
        --region $REGION `
        --query 'Vpcs[?IsDefault==`false`].VpcId' `
        --output text 2>$null
} catch { $null }

$VPCS = ($VPCS_RAW -split '\s+') | Where-Object { $_ -ne '' }

foreach ($VPC in $VPCS) {

    Write-Host ""
    Write-Host "Processing VPC: $VPC"

    # Delete remaining network interfaces if possible
    $ENIS_RAW = try {
        aws ec2 describe-network-interfaces `
            --region $REGION `
            --filters "Name=vpc-id,Values=$VPC" `
            --query 'NetworkInterfaces[?Status==`available`].NetworkInterfaceId' `
            --output text 2>$null
    } catch { $null }

    $ENIS = ($ENIS_RAW -split '\s+') | Where-Object { $_ -ne '' }

    foreach ($ENI in $ENIS) {
        Write-Host "Deleting ENI: $ENI"
        try {
            aws ec2 delete-network-interface --region $REGION --network-interface-id $ENI
        } catch {
            Write-Host "Warning: Failed to delete ENI $ENI - $($_.Exception.Message)"
        }
    }

    # Delete VPC endpoints
    $ENDPOINTS_RAW = try {
        aws ec2 describe-vpc-endpoints `
            --region $REGION `
            --filters "Name=vpc-id,Values=$VPC" `
            --query 'VpcEndpoints[].VpcEndpointId' `
            --output text 2>$null
    } catch { $null }

    $ENDPOINTS = ($ENDPOINTS_RAW -split '\s+') | Where-Object { $_ -ne '' }

    if ($ENDPOINTS) {
        Write-Host "Deleting VPC endpoints..."
        try {
            aws ec2 delete-vpc-endpoints --region $REGION --vpc-endpoint-ids $ENDPOINTS
        } catch {
            Write-Host "Warning: Failed to delete VPC endpoints - $($_.Exception.Message)"
        }
    }

    # Delete remaining subnets
    $SUBNETS_RAW = try {
        aws ec2 describe-subnets `
            --region $REGION `
            --filters "Name=vpc-id,Values=$VPC" `
            --query 'Subnets[].SubnetId' `
            --output text 2>$null
    } catch { $null }

    $SUBNETS = ($SUBNETS_RAW -split '\s+') | Where-Object { $_ -ne '' }

    foreach ($SUBNET in $SUBNETS) {
        Write-Host "Deleting subnet: $SUBNET"
        try {
            aws ec2 delete-subnet --region $REGION --subnet-id $SUBNET
        } catch {
            Write-Host "Warning: Failed to delete subnet $SUBNET - $($_.Exception.Message)"
        }
    }

    # Detach and delete Internet Gateways
    $IGWS_RAW = try {
        aws ec2 describe-internet-gateways `
            --region $REGION `
            --filters "Name=attachment.vpc-id,Values=$VPC" `
            --query 'InternetGateways[].InternetGatewayId' `
            --output text 2>$null
    } catch { $null }

    $IGWS = ($IGWS_RAW -split '\s+') | Where-Object { $_ -ne '' }

    foreach ($IGW in $IGWS) {
        Write-Host "Detaching Internet Gateway: $IGW"
        try {
            aws ec2 detach-internet-gateway --region $REGION --internet-gateway-id $IGW --vpc-id $VPC
        } catch {
            Write-Host "Warning: Failed to detach IGW $IGW - $($_.Exception.Message)"
        }
        try {
            aws ec2 delete-internet-gateway --region $REGION --internet-gateway-id $IGW
        } catch {
            Write-Host "Warning: Failed to delete IGW $IGW - $($_.Exception.Message)"
        }
    }

    # Delete non-default security groups
    $SECURITY_GROUPS_RAW = try {
        aws ec2 describe-security-groups `
            --region $REGION `
            --filters "Name=vpc-id,Values=$VPC" `
            --query 'SecurityGroups[?GroupName!=`default`].GroupId' `
            --output text 2>$null
    } catch { $null }

    $SECURITY_GROUPS = ($SECURITY_GROUPS_RAW -split '\s+') | Where-Object { $_ -ne '' }

    foreach ($SG in $SECURITY_GROUPS) {
        Write-Host "Deleting security group: $SG"
        try {
            aws ec2 delete-security-group --region $REGION --group-id $SG
        } catch {
            Write-Host "Warning: Failed to delete security group $SG - $($_.Exception.Message)"
        }
    }

    # Delete VPC
    Write-Host "Deleting VPC: $VPC"
    try {
        aws ec2 delete-vpc --region $REGION --vpc-id $VPC
    } catch {
        Write-Host "Warning: Failed to delete VPC $VPC - $($_.Exception.Message)"
    }
}


# ============================================================
# 12. FINAL VERIFICATION
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "                 FINAL VERIFICATION"
Write-Host "============================================================"

Write-Host ""
Write-Host "EC2:"
aws ec2 describe-instances `
    --region $REGION `
    --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" `
    --query 'Reservations[].Instances[].InstanceId'

Write-Host ""
Write-Host "EKS:"
aws eks list-clusters --region $REGION

Write-Host ""
Write-Host "ECR:"
aws ecr describe-repositories `
    --region $REGION `
    --query 'repositories[].repositoryName'

Write-Host ""
Write-Host "EBS:"
aws ec2 describe-volumes `
    --region $REGION `
    --query 'Volumes[].{ID:VolumeId,State:State,AttachedTo:Attachments[0].InstanceId}'

Write-Host ""
Write-Host "Load Balancers:"
aws elbv2 describe-load-balancers `
    --region $REGION `
    --query 'LoadBalancers[].LoadBalancerName'

Write-Host ""
Write-Host "NAT Gateways:"
aws ec2 describe-nat-gateways `
    --region $REGION `
    --filter "Name=state,Values=available,pending" `
    --query 'NatGateways[].NatGatewayId'

Write-Host ""
Write-Host "Elastic IPs:"
aws ec2 describe-addresses `
    --region $REGION `
    --query 'Addresses[].PublicIp'

Write-Host ""
Write-Host "S3:"
aws s3api list-buckets --query 'Buckets[].Name'

Write-Host ""
Write-Host "VPCs:"
aws ec2 describe-vpcs `
    --region $REGION `
    --query 'Vpcs[].{ID:VpcId,Default:IsDefault,CIDR:CidrBlock}'

Write-Host ""
Write-Host "============================================================"
Write-Host "              CLEANUP SCRIPT FINISHED"
Write-Host "============================================================"
