#!/bin/bash

# Exit codes
EXIT_SUCCESS=0
EXIT_INVALID_INPUT=1
EXIT_SSH_FAILED=2
EXIT_DOCKER_FAILED=3

# Set up logging
LOG_FILE="deploy_$(date +%Y%m%d_%H%M%S).log"

# Cleanup function
cleanup() {
    echo "Cleaning up temporary files..."
    rm -rf repo_temp repo_temp_deploy.tar.gz
}

# Set trap for cleanup on exit
trap cleanup EXIT

log_message() {
    echo "$(date '+%Y-%m-%d %H:%M:%S'): $1" | tee -a "$LOG_FILE"
}

echo "====== Production Grade Automated Deployment Script ======"
log_message "Starting deployment process"

# Get repository URL
read -p "Enter the Git Repository URL: " REPO_URL

if [ -z "$REPO_URL" ]; then
    log_message "ERROR: Repository URL cannot be empty"
    exit $EXIT_INVALID_INPUT
fi

if [[ $REPO_URL =~ ^(https:\/\/|git@)[^[:space:]]+\.git$ ]]; then
    log_message "Valid Git repository URL"
else
    log_message "ERROR: Invalid URL format"
    exit $EXIT_INVALID_INPUT
fi

# Get access token (hidden input)
echo -n "Enter your Personal Access Token: "
read -s ACCESS_TOKEN
echo

if [ -z "$ACCESS_TOKEN" ]; then
    log_message "ERROR: Access Token cannot be empty"
    exit $EXIT_INVALID_INPUT
fi

# Get branch
read -p "Enter the branch to deploy (default is 'main'): " BRANCH
BRANCH=${BRANCH:-main}
log_message "Using branch: $BRANCH"

echo "==== Ready to Receive Remote Server SSH details ===="

# Get username
read -p "Enter the Username for the remote Server: " USERNAME

if [ -z "$USERNAME" ]; then
    log_message "ERROR: Username cannot be empty"
    exit $EXIT_INVALID_INPUT
fi

# Get server IP
read -p "Enter the IP Address of the remote Server: " SERVER_IP

if [ -z "$SERVER_IP" ]; then
    log_message "ERROR: Server IP cannot be empty"
    exit $EXIT_INVALID_INPUT
fi

# Validate IP format
if ! [[ $SERVER_IP =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    log_message "WARNING: IP address format may be invalid"
fi

# Get SSH key path
read -p "Specify the path of your SSH private key (default is '~/.ssh/id_rsa'): " SSH_KEY_PATH
SSH_KEY_PATH=${SSH_KEY_PATH:-~/.ssh/id_rsa}
SSH_KEY_PATH="${SSH_KEY_PATH/#\~/$HOME}"

if [ ! -f "$SSH_KEY_PATH" ]; then
    log_message "ERROR: SSH key file not found at $SSH_KEY_PATH"
    exit $EXIT_SSH_FAILED
fi

# Get application port
read -p "Enter the Application Container Port (default is '3000'): " APP_PORT
APP_PORT=${APP_PORT:-3000}

# Validate port number
if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || [ "$APP_PORT" -lt 1 ] || [ "$APP_PORT" -gt 65535 ]; then
    log_message "ERROR: Invalid port number. Must be between 1-65535"
    exit $EXIT_INVALID_INPUT
fi

log_message "Using port: $APP_PORT for application deployment"

echo "==== Cloning Repository ===="

# Clean up any existing repo directory
rm -rf repo_temp

# Prepare authenticated URL (not logged)
AUTH_URL="https://$ACCESS_TOKEN@${REPO_URL#https://}"

# Check repository accessibility
if git ls-remote "$AUTH_URL" &>/dev/null; then
    log_message "Repository is accessible"
else
    log_message "ERROR: Repository is not accessible. Check URL and token"
    exit $EXIT_INVALID_INPUT
fi

# Clone repository
log_message "Cloning repository..."
if git clone -b "$BRANCH" "$AUTH_URL" repo_temp 2>&1 | grep -v "$ACCESS_TOKEN" | tee -a "$LOG_FILE"; then
    log_message "Repository cloned successfully"
else
    log_message "Failed to clone specific branch. Trying default branch..."
    if git clone "$AUTH_URL" repo_temp 2>&1 | grep -v "$ACCESS_TOKEN" | tee -a "$LOG_FILE"; then
        cd repo_temp || exit $EXIT_INVALID_INPUT
        if git checkout "$BRANCH" 2>/dev/null || git checkout -b "$BRANCH" "origin/$BRANCH" 2>/dev/null; then
            log_message "Checked out branch: $BRANCH"
        else
            log_message "ERROR: Branch $BRANCH not found"
            exit $EXIT_INVALID_INPUT
        fi
        cd ..
    else
        log_message "ERROR: Failed to clone repository"
        exit $EXIT_INVALID_INPUT
    fi
fi

echo "=== Verifying Docker Configuration ==="

cd repo_temp || exit $EXIT_INVALID_INPUT
if [ ! -f "Dockerfile" ] && [ ! -f "docker-compose.yml" ] && [ ! -f "docker-compose.yaml" ]; then
    log_message "ERROR: No Docker configuration found in repository"
    exit $EXIT_INVALID_INPUT
else
    log_message "Docker configuration found"
fi
cd .. || exit $EXIT_INVALID_INPUT

echo "=== Testing SSH Connection ==="

chmod 600 "$SSH_KEY_PATH"

log_message "Connecting to $USERNAME@$SERVER_IP..."
if ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes -i "$SSH_KEY_PATH" "$USERNAME@$SERVER_IP" "echo 'SSH connection successful'" 2>&1 | tee -a "$LOG_FILE"; then
    log_message "SSH connection established successfully"
else
    log_message "ERROR: SSH connection failed"
    exit $EXIT_SSH_FAILED
fi

echo "=== Preparing Remote Environment ==="

log_message "Installing required software on remote server..."

ssh -o StrictHostKeyChecking=no -o BatchMode=yes -i "$SSH_KEY_PATH" "$USERNAME@$SERVER_IP" 'bash -s' << 'ENDSSH'
    set -e
    
    echo "Updating package lists..."
    sudo apt-get update -y
    
    echo "Installing prerequisites..."
    sudo apt-get install -y curl apt-transport-https ca-certificates software-properties-common
    
    echo "Checking Docker installation..."
    if ! command -v docker &> /dev/null; then
        echo "Installing Docker..."
        curl -fsSL https://get.docker.com -o get-docker.sh
        sudo sh get-docker.sh
        rm get-docker.sh
        
        # Add user to docker group
        sudo usermod -aG docker $USER
        
        # Start and enable Docker
        sudo systemctl start docker
        sudo systemctl enable docker
        
        echo "✅ Docker installed successfully"
        echo "⚠️  NOTE: Will use sudo for docker commands in this session"
        echo "    (Group membership activates on next login)"
    else
        echo "Docker is already installed"
    fi
    
    echo "Checking Docker Compose installation..."
    if ! command -v docker-compose &> /dev/null; then
        echo "Installing Docker Compose..."
        sudo apt-get install -y docker-compose
    else
        echo "Docker Compose is already installed"
    fi
    
    echo "Checking Nginx installation..."
    if ! command -v nginx &> /dev/null; then
        echo "Installing Nginx..."
        sudo apt-get install -y nginx
        sudo systemctl start nginx
        sudo systemctl enable nginx
    else
        echo "Nginx is already installed"
    fi
    
    # Create sites-enabled directory if it doesn't exist
    sudo mkdir -p /etc/nginx/sites-available
    sudo mkdir -p /etc/nginx/sites-enabled
    
    echo "Verifying installations..."
    docker --version || echo "WARNING: Docker may need session restart"
    docker-compose --version
    nginx -v
ENDSSH

if [ $? -ne 0 ]; then
    log_message "ERROR: Failed to prepare remote environment"
    exit $EXIT_DOCKER_FAILED
fi

log_message "Remote environment prepared successfully"

echo "=== Transferring Files to Remote Server ==="

# Create optimized archive
log_message "Creating deployment archive..."
tar -czf repo_temp_deploy.tar.gz \
    --exclude='node_modules' \
    --exclude='.git' \
    --exclude='*.log' \
    --exclude='.DS_Store' \
    --exclude='coverage' \
    --exclude='dist' \
    --exclude='build' \
    --exclude='__pycache__' \
    --exclude='*.pyc' \
    --exclude='.pytest_cache' \
    repo_temp/

log_message "Transferring files to remote server..."
if scp -o BatchMode=yes -o ConnectTimeout=60 -o ServerAliveInterval=60 -o Compression=yes \
    -i "$SSH_KEY_PATH" repo_temp_deploy.tar.gz "$USERNAME@$SERVER_IP:~/"; then
    log_message "Files transferred successfully"
else
    log_message "ERROR: File transfer failed"
    exit $EXIT_DOCKER_FAILED
fi

log_message "Extracting files on remote server..."
ssh -o StrictHostKeyChecking=no -o BatchMode=yes -i "$SSH_KEY_PATH" "$USERNAME@$SERVER_IP" \
    "rm -rf ~/repo_temp && tar -xzf ~/repo_temp_deploy.tar.gz && rm ~/repo_temp_deploy.tar.gz"

if [ $? -ne 0 ]; then
    log_message "ERROR: Failed to extract files on remote server"
    exit $EXIT_DOCKER_FAILED
fi

echo "=== Deploying Application on Remote Server ==="

log_message "Building and running Docker containers..."

# Use a properly escaped remote script
ssh -o StrictHostKeyChecking=no -o BatchMode=yes -i "$SSH_KEY_PATH" "$USERNAME@$SERVER_IP" "bash -s $APP_PORT" << 'ENDSSH'
    set -e
    
    APP_PORT=$1
    
    echo "=== Navigating to project directory ==="
    cd ~/repo_temp || exit 1
    
    echo "Using application port: $APP_PORT"
    
    echo "=== Checking for port conflicts ==="
    if netstat -tuln 2>/dev/null | grep -q ":$APP_PORT "; then
        echo "WARNING: Port $APP_PORT is already in use. Stopping existing containers..."
    fi
    
    echo "=== Stopping existing containers ==="
    # Use sudo if docker command fails without it
    DOCKER_CMD="docker"
    if ! docker ps &>/dev/null; then
        echo "Using sudo for docker commands..."
        DOCKER_CMD="sudo docker"
        COMPOSE_CMD="sudo docker-compose"
    else
        COMPOSE_CMD="docker-compose"
    fi
    
    if [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
        $COMPOSE_CMD down 2>/dev/null || true
    else
        $DOCKER_CMD stop my_app_container 2>/dev/null || true
        $DOCKER_CMD rm my_app_container 2>/dev/null || true
    fi
    
    echo "=== Building and starting containers ==="
    if [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
        echo "Using docker-compose for deployment..."
        
        # Export APP_PORT for docker-compose
        export APP_PORT=$APP_PORT
        
        # Build and start with docker-compose
        if $COMPOSE_CMD up -d --build; then
            echo "Docker Compose deployment successful"
        else
            echo "ERROR: Docker Compose deployment failed"
            $COMPOSE_CMD logs --tail=50
            exit 1
        fi
        
    elif [ -f "Dockerfile" ]; then
        echo "Using Dockerfile for deployment..."
        
        # Build image
        if $DOCKER_CMD build -t my_app_image .; then
            echo "Docker image built successfully"
        else
            echo "ERROR: Docker build failed"
            exit 1
        fi
        
        # Run container
        if $DOCKER_CMD run -d -p $APP_PORT:$APP_PORT --name my_app_container --restart unless-stopped my_app_image; then
            echo "Docker container started successfully"
        else
            echo "ERROR: Failed to start Docker container"
            exit 1
        fi
    else
        echo "ERROR: No Dockerfile or docker-compose.yml found"
        exit 1
    fi
    
    echo "=== Waiting for container startup ==="
    sleep 10
    
    echo "=== Validating Container Status ==="
    if [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
        $COMPOSE_CMD ps
        echo ""
        echo "Container logs:"
        $COMPOSE_CMD logs --tail=30
        
        running_containers=$($COMPOSE_CMD ps --services --filter "status=running" 2>/dev/null | wc -l)
        if [ $running_containers -eq 0 ]; then
            echo "ERROR: No containers are running"
            exit 1
        fi
        echo "✅ $running_containers container(s) running"
    else
        $DOCKER_CMD ps -f name=my_app_container
        echo ""
        echo "Container logs:"
        $DOCKER_CMD logs my_app_container --tail=30
        
        if ! $DOCKER_CMD ps | grep -q my_app_container; then
            echo "ERROR: Container is not running"
            exit 1
        fi
        echo "✅ Container is running"
    fi
    
    echo "=== Testing Application Accessibility ==="
    sleep 5
    
    # Check if port is listening
    if netstat -tuln | grep -q ":$APP_PORT "; then
        echo "✅ Port $APP_PORT is listening"
    else
        echo "❌ Port $APP_PORT is not accessible"
        echo "Checking container processes..."
        if [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
            docker-compose top
        else
            docker top my_app_container
        fi
    fi
    
    # Try to connect to the application
    max_attempts=5
    attempt=1
    while [ $attempt -le $max_attempts ]; do
        echo "Attempt $attempt/$max_attempts: Testing http://localhost:$APP_PORT"
        if curl -f -m 10 http://localhost:$APP_PORT >/dev/null 2>&1; then
            echo "✅ Application is responding on port $APP_PORT"
            break
        else
            if [ $attempt -eq $max_attempts ]; then
                echo "⚠️  Application not responding after $max_attempts attempts"
                echo "This may be normal if your app takes time to start up"
            else
                echo "Not ready yet, waiting..."
                sleep 5
            fi
        fi
        attempt=$((attempt + 1))
    done
    
    echo "=== Configuring Nginx Reverse Proxy ==="
    
    # Get server public IP
    SERVER_PUBLIC_IP=$(curl -s -m 10 ifconfig.me || echo "localhost")
    echo "Server public IP: $SERVER_PUBLIC_IP"
    
    # Remove default Nginx config
    sudo rm -f /etc/nginx/sites-enabled/default
    
    # Create Nginx configuration file
    sudo tee /etc/nginx/sites-available/app > /dev/null << NGINXCONF
server {
    listen 80;
    server_name $SERVER_PUBLIC_IP _;

    location / {
        proxy_pass http://localhost:$APP_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # WebSocket support
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        
        # Timeouts
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
    }
}
NGINXCONF
    
    # Enable the site
    sudo ln -sf /etc/nginx/sites-available/app /etc/nginx/sites-enabled/app
    
    # Test and reload Nginx
    echo "Testing Nginx configuration..."
    if sudo nginx -t; then
        echo "Nginx configuration is valid"
        sudo systemctl reload nginx
        echo "✅ Nginx reloaded successfully"
    else
        echo "ERROR: Nginx configuration test failed"
        exit 1
    fi
    
    echo "=== Final Deployment Validation ==="
    
    # Wait for everything to stabilize
    sleep 10
    
    # Validate Docker service
    if systemctl is-active --quiet docker; then
        echo "✅ Docker service is running"
    else
        echo "❌ Docker service is not running"
        exit 1
    fi
    
    # Validate container
    if [ -f "docker-compose.yml" ] || [ -f "docker-compose.yaml" ]; then
        if docker-compose ps --services --filter "status=running" 2>/dev/null | grep -q .; then
            echo "✅ Docker containers are running"
        else
            echo "❌ No containers are running"
            exit 1
        fi
    else
        if docker ps | grep -q my_app_container; then
            echo "✅ Application container is running"
        else
            echo "❌ Application container is not running"
            exit 1
        fi
    fi
    
    # Validate Nginx
    if systemctl is-active --quiet nginx; then
        echo "✅ Nginx is running"
    else
        echo "❌ Nginx is not running"
        exit 1
    fi
    
    # Final connectivity tests
    echo ""
    echo "=== Connectivity Tests ==="
    
    if curl -f -m 10 http://localhost:$APP_PORT >/dev/null 2>&1; then
        echo "✅ Application responds directly on port $APP_PORT"
    else
        echo "⚠️  Direct application access failed (may need more startup time)"
    fi
    
    if curl -f -m 10 http://localhost >/dev/null 2>&1; then
        echo "✅ Nginx reverse proxy is working"
    else
        echo "⚠️  Nginx proxy test failed (may need more startup time)"
    fi
    
    echo ""
    echo "==================================================="
    echo "🎉 Deployment Script Completed!"
    echo "==================================================="
    echo "📍 Direct access: http://$SERVER_PUBLIC_IP:$APP_PORT"
    echo "🌐 Via Nginx: http://$SERVER_PUBLIC_IP"
    echo ""
    echo "Note: If the application isn't responding immediately,"
    echo "it may still be initializing. Wait a minute and try again."
    echo "==================================================="
ENDSSH

REMOTE_EXIT_CODE=$?

if [ $REMOTE_EXIT_CODE -ne 0 ]; then
    log_message "ERROR: Deployment failed on remote server (exit code: $REMOTE_EXIT_CODE)"
    exit $EXIT_DOCKER_FAILED
fi

log_message "Deployment completed successfully!"
echo ""
echo "========================================"
echo "🎉 Deployment Successful!"
echo "========================================"
echo "📍 Your application is accessible at:"
echo "   - http://$SERVER_IP (via Nginx)"
echo "   - http://$SERVER_IP:$APP_PORT (direct)"
echo ""
echo "📋 Deployment log saved to: $LOG_FILE"
echo "========================================"

exit $EXIT_SUCCESS