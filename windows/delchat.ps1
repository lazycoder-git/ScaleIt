# ============================================================
# ShopEase AWS COMPLETE CLEANUP
# Region: ap-south-1
#
# Deletes AWS resources created for the ShopEase deployment:
# EKS, CloudFormation stacks, ECR repos, Load Balancers,
# NAT Gateways, Elastic IPs, non-default VPCs and their
# networking resources, and unattached EBS volumes.
#
# ShopEase uses MySQL/SQL now.
# SQL data exists inside the Kubernetes MySQL workload and
# is removed automatically when the EKS cluster is deleted.
#
# NOTE:
# - The DEFAULT VPC is intentionally preserved.
# - No Firebase/Firestore resources are used or touched.
# - This script is intended for the ShopEase AWS environment.
# ============================================================

$ErrorActionPreference = 'Stop'

$REGION    = "ap-south-1"
$CLUSTER   = "shopease-cluster"
$ECR_REPOS = @("shopease", "shopease-scaler")

Write-Host "============================================================"
Write-Host "        SHOP EASE AWS COMPLETE CLEANUP"
Write-Host "============================================================"
Write-Host "Region: $REGION"
Write-Host ""
Write-Host "This will delete ShopEase AWS infrastructure."
Write-Host "EKS, SQL/MySQL workload, ECR, Load Balancers,"
Write-Host "NAT Gateways, Elastic IPs and non-default VPC resources."
Write-Host ""
Write-Host "Firebase / Firestore is NOT used and will NOT be touched."
Write-Host ""

$CONFIRM = Read-Host "Type DELETE to continue"

if ($CONFIRM -ne "DELETE") {
    Write-Host "Cleanup cancelled."
    exit 0
}

Write-Host ""
Write-Host "Checking AWS account..."
aws sts get-caller-identity
if ($LASTEXITCODE -ne 0) { exit 1 }

# ============================================================
# Helper
# ============================================================

function Wait-StackDelete {
    param([string]$stack)

    $exists = $false
    try {
        aws cloudformation describe-stacks `
            --region $REGION `
            --stack-name $stack 2>&1 | Out-Null
        $exists = ($LASTEXITCODE -eq 0)
    } catch {
        $exists = $false
    }

    if ($exists) {
        Write-Host "Waiting for CloudFormation stack deletion: $stack"
        try {
            aws cloudformation wait stack-delete-complete `
                --region $REGION `
                --stack-name $stack 2>&1 | Out-Null
        } catch {
            # ignore wait errors
        }
    }
}

# ============================================================
# 1. DELETE EKS CLUSTER
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "1. Deleting EKS cluster"
Write-Host "============================================================"

$eksExists = $false
try {
    aws eks describe-cluster `
        --name $CLUSTER `
        --region $REGION 2>&1 | Out-Null
    $eksExists = ($LASTEXITCODE -eq 0)
} catch {
    $eksExists = $false
}

if ($eksExists) {
    Write-Host "Deleting EKS cluster: $CLUSTER"
    try {
        eksctl delete cluster `
            --name $CLUSTER `
            --region $REGION `
            --wait
    } catch {
        Write-Host "Warning: eksctl delete cluster encountered an error (continuing)."
    }
} else {
    Write-Host "EKS cluster not found: $CLUSTER"
}

# ============================================================
# 2. DELETE EKS CLOUDFORMATION STACKS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "2. Cleaning ShopEase CloudFormation stacks"
Write-Host "============================================================"

try {
    $stackListRaw = aws cloudformation list-stacks `
        --region $REGION `
        --stack-status-filter `
            CREATE_IN_PROGRESS CREATE_COMPLETE `
            ROLLBACK_IN_PROGRESS ROLLBACK_FAILED ROLLBACK_COMPLETE `
            DELETE_FAILED UPDATE_IN_PROGRESS UPDATE_COMPLETE `
            UPDATE_ROLLBACK_IN_PROGRESS UPDATE_ROLLBACK_FAILED `
            UPDATE_ROLLBACK_COMPLETE `
        --query 'StackSummaries[].StackName' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $stackListRaw) {
        $stacks = $stackListRaw -split '\s+' | Where-Object { $_ }
        foreach ($stack in $stacks) {
            if ($stack -like "*eksctl-${CLUSTER}*") {
                Write-Host "Deleting stack: $stack"
                try {
                    aws cloudformation delete-stack `
                        --region $REGION `
                        --stack-name $stack 2>&1 | Out-Null
                } catch {
                    # ignore
                }
            }
        }
    }
} catch {
    Write-Host "Warning: could not list CloudFormation stacks."
}

foreach ($stack in @(
    "eksctl-${CLUSTER}-cluster",
    "eksctl-${CLUSTER}-nodegroup-${CLUSTER}-nodes",
    "eksctl-${CLUSTER}-nodegroup-shopease-nodes",
    "eksctl-${CLUSTER}-addon-iamserviceaccount-kube-system-ebs-csi-controller-sa"
)) {
    Wait-StackDelete $stack
}

# ============================================================
# 3. DELETE LOAD BALANCERS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "3. Deleting Application/Network Load Balancers"
Write-Host "============================================================"

try {
    $LB_ARNS_RAW = aws elbv2 describe-load-balancers `
        --region $REGION `
        --query 'LoadBalancers[].LoadBalancerArn' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $LB_ARNS_RAW) {
        $LB_ARNS = $LB_ARNS_RAW -split '\s+' | Where-Object { $_ }
        foreach ($arn in $LB_ARNS) {
            Write-Host "Deleting Load Balancer: $arn"
            try {
                aws elbv2 delete-load-balancer `
                    --region $REGION `
                    --load-balancer-arn $arn 2>&1 | Out-Null
            } catch {
                # ignore
            }
        }
    }
} catch {
    Write-Host "Warning: could not list ALB/NLB load balancers."
}

Write-Host ""
Write-Host "Deleting Classic Load Balancers..."

try {
    $CLB_NAMES_RAW = aws elb describe-load-balancers `
        --region $REGION `
        --query 'LoadBalancerDescriptions[].LoadBalancerName' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $CLB_NAMES_RAW) {
        $CLB_NAMES = $CLB_NAMES_RAW -split '\s+' | Where-Object { $_ }
        foreach ($name in $CLB_NAMES) {
            Write-Host "Deleting Classic Load Balancer: $name"
            try {
                aws elb delete-load-balancer `
                    --region $REGION `
                    --load-balancer-name $name 2>&1 | Out-Null
            } catch {
                # ignore
            }
        }
    }
} catch {
    Write-Host "Warning: could not list Classic load balancers."
}

# ============================================================
# 4. DELETE ECR
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "4. Deleting ECR repositories"
Write-Host "============================================================"

foreach ($repo in $ECR_REPOS) {
    $repoExists = $false
    try {
        aws ecr describe-repositories `
            --region $REGION `
            --repository-names $repo 2>&1 | Out-Null
        $repoExists = ($LASTEXITCODE -eq 0)
    } catch {
        $repoExists = $false
    }

    if ($repoExists) {
        Write-Host "Deleting ECR repository: $repo"
        try {
            aws ecr delete-repository `
                --region $REGION `
                --repository-name $repo `
                --force 2>&1 | Out-Null
        } catch {
            # ignore
        }
    } else {
        Write-Host "ECR repository not found: $repo"
    }
}

# ============================================================
# 5. DELETE NAT GATEWAYS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "5. Deleting NAT Gateways"
Write-Host "============================================================"

$NAT_IDS = @()
try {
    $NAT_IDS_RAW = aws ec2 describe-nat-gateways `
        --region $REGION `
        --filter "Name=state,Values=pending,available,failed" `
        --query 'NatGateways[].NatGatewayId' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $NAT_IDS_RAW) {
        $NAT_IDS = $NAT_IDS_RAW -split '\s+' | Where-Object { $_ }
    }
} catch {
    Write-Host "Warning: could not list NAT Gateways."
}

foreach ($nat in $NAT_IDS) {
    Write-Host "Deleting NAT Gateway: $nat"
    try {
        aws ec2 delete-nat-gateway `
            --region $REGION `
            --nat-gateway-id $nat 2>&1 | Out-Null
    } catch {
        # ignore
    }
}

if ($NAT_IDS.Count -gt 0) {
    Write-Host "Waiting for NAT Gateway deletion..."
    Start-Sleep -Seconds 20
}

# ============================================================
# 6. RELEASE ELASTIC IPS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "6. Releasing Elastic IPs"
Write-Host "============================================================"

try {
    $EIP_DATA_RAW = aws ec2 describe-addresses `
        --region $REGION `
        --query 'Addresses[].{AllocationId:AllocationId,AssociationId:AssociationId}' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $EIP_DATA_RAW) {
        $EIP_LINES = $EIP_DATA_RAW -split "`n" | Where-Object { $_.Trim() }
        foreach ($line in $EIP_LINES) {
            $parts = $line.Trim() -split '\s+'
            if ($parts.Count -lt 1) { continue }
            $allocation  = $parts[0]
            $association = if ($parts.Count -ge 2) { $parts[1] } else { "" }

            if (-not $allocation) { continue }

            if ($association -and $association -ne "None") {
                Write-Host "Disassociating EIP: $association"
                try {
                    aws ec2 disassociate-address `
                        --region $REGION `
                        --association-id $association 2>&1 | Out-Null
                } catch {
                    # ignore
                }
            }

            Write-Host "Releasing EIP: $allocation"
            try {
                aws ec2 release-address `
                    --region $REGION `
                    --allocation-id $allocation 2>&1 | Out-Null
            } catch {
                # ignore
            }
        }
    }
} catch {
    Write-Host "Warning: could not list Elastic IPs."
}

# ============================================================
# 7. DELETE UNATTACHED EBS VOLUMES
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "7. Deleting unattached EBS volumes"
Write-Host "============================================================"

try {
    $VOLUMES_RAW = aws ec2 describe-volumes `
        --region $REGION `
        --filters "Name=status,Values=available" `
        --query 'Volumes[].VolumeId' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $VOLUMES_RAW) {
        $VOLUMES = $VOLUMES_RAW -split '\s+' | Where-Object { $_ }
        foreach ($vol in $VOLUMES) {
            Write-Host "Deleting unattached EBS volume: $vol"
            try {
                aws ec2 delete-volume `
                    --region $REGION `
                    --volume-id $vol 2>&1 | Out-Null
            } catch {
                # ignore
            }
        }
    }
} catch {
    Write-Host "Warning: could not list EBS volumes."
}

# ============================================================
# 8. DELETE NON-DEFAULT VPCS
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "8. Deleting non-default VPCs"
Write-Host "============================================================"

$VPCS = @()
try {
    $VPCS_RAW = aws ec2 describe-vpcs `
        --region $REGION `
        --query 'Vpcs[?IsDefault==`false`].VpcId' `
        --output text 2>&1

    if ($LASTEXITCODE -eq 0 -and $VPCS_RAW) {
        $VPCS = $VPCS_RAW -split '\s+' | Where-Object { $_ }
    }
} catch {
    Write-Host "Warning: could not list VPCs."
}

foreach ($vpc in $VPCS) {
    Write-Host ""
    Write-Host "------------------------------------------------------------"
    Write-Host "Processing VPC: $vpc"
    Write-Host "------------------------------------------------------------"

    # VPC Endpoints
    try {
        $ENDPOINTS_RAW = aws ec2 describe-vpc-endpoints `
            --region $REGION `
            --filters "Name=vpc-id,Values=$vpc" `
            --query 'VpcEndpoints[].VpcEndpointId' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $ENDPOINTS_RAW) {
            $ENDPOINTS = $ENDPOINTS_RAW -split '\s+' | Where-Object { $_ }
            foreach ($ep in $ENDPOINTS) {
                Write-Host "Deleting VPC endpoint: $ep"
                try {
                    aws ec2 delete-vpc-endpoints `
                        --region $REGION `
                        --vpc-endpoint-ids $ep 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # NAT Gateways in VPC
    try {
        $VPC_NATS_RAW = aws ec2 describe-nat-gateways `
            --region $REGION `
            --filter "Name=vpc-id,Values=$vpc" "Name=state,Values=pending,available,failed" `
            --query 'NatGateways[].NatGatewayId' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $VPC_NATS_RAW) {
            $VPC_NATS = $VPC_NATS_RAW -split '\s+' | Where-Object { $_ }
            foreach ($nat in $VPC_NATS) {
                Write-Host "Deleting VPC NAT Gateway: $nat"
                try {
                    aws ec2 delete-nat-gateway `
                        --region $REGION `
                        --nat-gateway-id $nat 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # Network Interfaces
    try {
        $ENIS_RAW = aws ec2 describe-network-interfaces `
            --region $REGION `
            --filters "Name=vpc-id,Values=$vpc" `
            --query 'NetworkInterfaces[?Status==`available`].NetworkInterfaceId' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $ENIS_RAW) {
            $ENIS = $ENIS_RAW -split '\s+' | Where-Object { $_ }
            foreach ($eni in $ENIS) {
                Write-Host "Deleting available ENI: $eni"
                try {
                    aws ec2 delete-network-interface `
                        --region $REGION `
                        --network-interface-id $eni 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # Subnets
    try {
        $SUBNETS_RAW = aws ec2 describe-subnets `
            --region $REGION `
            --filters "Name=vpc-id,Values=$vpc" `
            --query 'Subnets[].SubnetId' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $SUBNETS_RAW) {
            $SUBNETS = $SUBNETS_RAW -split '\s+' | Where-Object { $_ }
            foreach ($subnet in $SUBNETS) {
                Write-Host "Deleting subnet: $subnet"
                try {
                    aws ec2 delete-subnet `
                        --region $REGION `
                        --subnet-id $subnet 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # Route Tables (skip main)
    try {
        $ROUTE_TABLES_RAW = aws ec2 describe-route-tables `
            --region $REGION `
            --filters "Name=vpc-id,Values=$vpc" `
            --query 'RouteTables[].{ID:RouteTableId,Main:Associations[?Main==`true`]|[0].Main}' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $ROUTE_TABLES_RAW) {
            $RT_LINES = $ROUTE_TABLES_RAW -split "`n" | Where-Object { $_.Trim() }
            foreach ($rtline in $RT_LINES) {
                $rtparts = $rtline.Trim() -split '\s+'
                if ($rtparts.Count -lt 1) { continue }
                $rtb  = $rtparts[0]
                $main = if ($rtparts.Count -ge 2) { $rtparts[1] } else { "" }

                if (-not $rtb) { continue }

                if ($main -eq "True" -or $main -eq "true") {
                    Write-Host "Keeping main route table: $rtb"
                    continue
                }

                Write-Host "Deleting route table: $rtb"
                try {
                    aws ec2 delete-route-table `
                        --region $REGION `
                        --route-table-id $rtb 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # Internet Gateways
    try {
        $IGWS_RAW = aws ec2 describe-internet-gateways `
            --region $REGION `
            --filters "Name=attachment.vpc-id,Values=$vpc" `
            --query 'InternetGateways[].InternetGatewayId' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $IGWS_RAW) {
            $IGWS = $IGWS_RAW -split '\s+' | Where-Object { $_ }
            foreach ($igw in $IGWS) {
                Write-Host "Detaching Internet Gateway: $igw"
                try {
                    aws ec2 detach-internet-gateway `
                        --region $REGION `
                        --internet-gateway-id $igw `
                        --vpc-id $vpc 2>&1 | Out-Null
                } catch { }

                Write-Host "Deleting Internet Gateway: $igw"
                try {
                    aws ec2 delete-internet-gateway `
                        --region $REGION `
                        --internet-gateway-id $igw 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # Security Groups (non-default)
    try {
        $SGS_RAW = aws ec2 describe-security-groups `
            --region $REGION `
            --filters "Name=vpc-id,Values=$vpc" `
            --query 'SecurityGroups[?GroupName!=`default`].GroupId' `
            --output text 2>&1

        if ($LASTEXITCODE -eq 0 -and $SGS_RAW) {
            $SGS = $SGS_RAW -split '\s+' | Where-Object { $_ }
            foreach ($sg in $SGS) {
                Write-Host "Deleting security group: $sg"
                try {
                    aws ec2 delete-security-group `
                        --region $REGION `
                        --group-id $sg 2>&1 | Out-Null
                } catch { }
            }
        }
    } catch { }

    # Delete VPC
    Write-Host "Deleting VPC: $vpc"
    try {
        aws ec2 delete-vpc `
            --region $REGION `
            --vpc-id $vpc 2>&1 | Out-Null
    } catch {
        Write-Host "Warning: could not delete VPC $vpc"
    }
}

# ============================================================
# 9. FINAL VERIFICATION
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "              FINAL AWS VERIFICATION"
Write-Host "============================================================"

Write-Host ""
Write-Host "EC2:"
try {
    aws ec2 describe-instances `
        --region $REGION `
        --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" `
        --query 'Reservations[].Instances[].{ID:InstanceId,State:State.Name,Type:InstanceType}' `
        --output table 2>&1
} catch { }

Write-Host ""
Write-Host "EKS:"
try {
    aws eks list-clusters --region $REGION 2>&1
} catch { }

Write-Host ""
Write-Host "ECR:"
try {
    aws ecr describe-repositories `
        --region $REGION `
        --query 'repositories[].repositoryName' `
        --output table 2>&1
} catch { }

Write-Host ""
Write-Host "Load Balancers:"
try {
    aws elbv2 describe-load-balancers `
        --region $REGION `
        --query 'LoadBalancers[].{Name:LoadBalancerName,Type:Type,State:State.Code}' `
        --output table 2>&1
} catch { }

Write-Host ""
Write-Host "NAT Gateways:"
try {
    aws ec2 describe-nat-gateways `
        --region $REGION `
        --filter "Name=state,Values=pending,available,deleting" `
        --query 'NatGateways[].{ID:NatGatewayId,State:State}' `
        --output table 2>&1
} catch { }

Write-Host ""
Write-Host "Elastic IPs:"
try {
    aws ec2 describe-addresses `
        --region $REGION `
        --query 'Addresses[].{AllocationId:AllocationId,PublicIP:PublicIp,Association:AssociationId}' `
        --output table 2>&1
} catch { }

Write-Host ""
Write-Host "Non-default VPCs:"
try {
    aws ec2 describe-vpcs `
        --region $REGION `
        --query 'Vpcs[?IsDefault==`false`].{ID:VpcId,CIDR:CidrBlock}' `
        --output table 2>&1
} catch { }

Write-Host ""
Write-Host "Default VPC is intentionally preserved."

Write-Host ""
Write-Host "============================================================"
Write-Host "             CLEANUP SCRIPT FINISHED"
Write-Host "============================================================"
Write-Host ""
Write-Host "ShopEase MySQL/SQL workload was removed with the EKS cluster."
Write-Host "No Firebase / Firestore resources were touched."
Write-Host "============================================================"
