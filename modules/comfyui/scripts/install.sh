#!/usr/bin/env bash
# install.sh: Installation steps for ComfyUI

# Source shared libraries
[ -z "$SCRIPT_DIR" ] && SCRIPT_DIR=$(dirname "${BASH_SOURCE[0]}")
source "$SCRIPT_DIR/logger.sh"

# Create directory structures
create_directories() {
    log_section "Creating directory structure"
    
    # Add debugging to see what's in DIRECTORIES
    log_debug "Directory types: ${!DIRECTORIES[*]}"
    
    for dir_type in "${!DIRECTORIES[@]}"; do
        log_debug "Creating $dir_type directories: ${DIRECTORIES[$dir_type]}"
        for dir in ${DIRECTORIES[$dir_type]}; do
            mkdir -p "$dir"
            log_debug "Created: $dir"
        done
    done
    
    log_info "All directories created successfully"
}

# Install ComfyUI core
install_comfyui() {
    log_section "Installing ComfyUI $COMFY_VERSION"
    
    # Remove existing directory (but keep symlinked content safe)
    log_info "Preparing fresh installation in $CODE_DIR"
    rm -rf "$CODE_DIR"
    mkdir -p "$CODE_DIR"
    
    # Copy the ComfyUI source
    log_info "Copying ComfyUI source code"
    cp -r "$COMFYUI_SRC"/* "$CODE_DIR/"
    echo "$COMFY_VERSION" > "$CODE_DIR/VERSION"
    
    # Copy persistence scripts
    cp -f "$PERSISTENCE_MAIN_SCRIPT" "$CODE_DIR/persistent_main.py" 2>/dev/null || true
    
    # Ensure proper permissions
    chmod -R u+rw "$CODE_DIR"
    
    # Ensure model directories exist in the CODE_DIR for symlinks
    mkdir -p "$CODE_DIR/models"
    
    log_info "ComfyUI core installed successfully"
}

# Install/update ComfyUI-Manager
install_comfyui_manager() {
    log_section "Setting up ComfyUI-Manager config"
    # ComfyUI-Manager itself is now installed via install_pinned_custom_nodes.
    # This function only writes its config file.

    # Create ComfyUI-Manager config
    mkdir -p "$CODE_DIR/user/default/ComfyUI-Manager"
    cat > "$CODE_DIR/user/default/ComfyUI-Manager/config.ini" << 'CONFIG_EOF'
[default]
config_version=0.7
[manager]
control_net_model_dir=\models\controlnet
upscale_model_dir=\models\upscale_models
lora_model_dir=\models\loras
vae_model_dir=\models\vae
gligen_model_dir=\models\gligen
checkpoint_dir=\models\checkpoints
custom_nodes_dir=custom_nodes
clip_vision_dir=\models\clip_vision
embedding_dir=\models\embeddings
loras_dir=\models\loras
prevent_direct_install=True
privileged_hosting=False
CONFIG_EOF

    log_info "ComfyUI-Manager setup completed"
}

# Install model downloader extension
install_model_downloader() {
    log_section "Setting up model downloader"
    
    # Ensure fresh installation
    if [ -d "$MODEL_DOWNLOADER_PERSISTENT_DIR" ]; then
        log_info "Removing existing model downloader for fresh install"
        rm -rf "$MODEL_DOWNLOADER_PERSISTENT_DIR"
    fi
    
    # Create directories
    mkdir -p "$MODEL_DOWNLOADER_PERSISTENT_DIR/js"
    
    # Install model downloader to persistent directory
    log_info "Copying model downloader files"
    cp -r "$MODEL_DOWNLOADER_DIR"/* "$MODEL_DOWNLOADER_PERSISTENT_DIR/"
    
    # Backward compatibility
    cp "$MODEL_DOWNLOADER_PERSISTENT_DIR/model_downloader_patch.py" "$CODE_DIR/model_downloader_patch.py"
    
    # Ensure frontend integration works through custom node approach
    if [ -d "$CUSTOM_NODE_DIR/model_downloader" ]; then
        log_info "Model downloader extension installed successfully"
    else
        log_warn "Model downloader extension could not be verified"
    fi
}

# Detect GPU and determine PyTorch installation
detect_pytorch_version() {
    local TORCH_INSTALL=""

    # Check for NVIDIA GPU
    if command -v nvidia-smi &> /dev/null && nvidia-smi &> /dev/null; then
        log_info "NVIDIA GPU detected, using CUDA" >&2
        TORCH_INSTALL="--pre torch torchvision torchaudio --index-url https://download.pytorch.org/whl/nightly/cu124"
    # Check for AMD GPU via ROCm device node or lspci
    elif [ -e /dev/kfd ] || (command -v lspci &> /dev/null && lspci 2>/dev/null | grep -qi "amd\|radeon\|advanced micro"); then
        log_info "AMD GPU detected, using ROCm" >&2
        TORCH_INSTALL="torch torchvision torchaudio --index-url https://download.pytorch.org/whl/rocm7.2"
    elif [[ "$OSTYPE" == "darwin"* ]] && [[ $(uname -m) == "arm64" ]]; then
        log_info "Apple Silicon detected, using MPS acceleration" >&2
        TORCH_INSTALL="--pre torch torchvision torchaudio --index-url https://download.pytorch.org/whl/nightly/cpu"
    else
        log_info "No GPU detected, using CPU-only PyTorch" >&2
        TORCH_INSTALL="--pre torch torchvision torchaudio --index-url https://download.pytorch.org/whl/nightly/cpu"
    fi

    echo "$TORCH_INSTALL"
}

# Check if AMD GPU is present
is_amd_gpu() {
    [ -e /dev/kfd ] || (command -v lspci &> /dev/null && lspci 2>/dev/null | grep -qi "amd\|radeon\|advanced micro")
}

# Setup Python virtual environment
setup_venv() {
    log_section "Setting up Python environment"
    
    if [ ! -x "$COMFY_VENV/bin/python" ]; then
        log_info "Creating virtual environment for ComfyUI at $COMFY_VENV"
        rm -rf "$COMFY_VENV"
        "$PYTHON_ENV/bin/python" -m venv "$COMFY_VENV"
        
        # Install dependencies
        log_info "Installing Python dependencies"
        "$COMFY_VENV/bin/pip" install --upgrade pip
        "$COMFY_VENV/bin/pip" install $BASE_PACKAGES
        local TORCH_INSTALL=$(detect_pytorch_version)
        log_info "Installing PyTorch: $TORCH_INSTALL"
        "$COMFY_VENV/bin/pip" install $TORCH_INSTALL
        
        "$COMFY_VENV/bin/pip" install $ADDITIONAL_PACKAGES
        
        log_info "Python environment setup complete"
    else
        log_info "Using existing Python environment"
        # Check if we need to upgrade PyTorch for GPU support
        local gpu_check_file="$COMFY_VENV/.gpu_checked"
        if [ ! -f "$gpu_check_file" ]; then
            local gpu_test_result=1
            if command -v nvidia-smi &> /dev/null && nvidia-smi &> /dev/null; then
                LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}" "$COMFY_VENV/bin/python" -c "import torch; exit(0 if torch.cuda.is_available() else 1)" 2>/dev/null && gpu_test_result=0
                if [ $gpu_test_result -ne 0 ]; then
                    log_warn "CUDA not available in current PyTorch installation, reinstalling..."
                    "$COMFY_VENV/bin/pip" uninstall -y torch torchvision torchaudio
                    "$COMFY_VENV/bin/pip" install $(detect_pytorch_version)
                else
                    log_info "PyTorch already has CUDA support"
                fi
            elif is_amd_gpu; then
                "$COMFY_VENV/bin/python" -c "import torch; exit(0 if torch.cuda.is_available() else 1)" 2>/dev/null && gpu_test_result=0
                if [ $gpu_test_result -ne 0 ]; then
                    log_warn "ROCm not available in current PyTorch installation, reinstalling..."
                    "$COMFY_VENV/bin/pip" uninstall -y torch torchvision torchaudio
                    "$COMFY_VENV/bin/pip" install $(detect_pytorch_version)
                else
                    log_info "PyTorch already has ROCm support"
                fi
            fi
            touch "$gpu_check_file"
        else
            log_debug "Skipping GPU check (already verified)"
        fi
    fi
}

# Symlink the Nix-pinned custom nodes from $CUSTOM_NODES_SRC into the
# persistent custom_nodes directory. Each node becomes a symlink to its
# /nix/store path, so versions are fully reproducible. Any directories the
# user added by hand (non-symlinks) are left untouched.
install_pinned_custom_nodes() {
    log_section "Installing pinned custom nodes"

    if [ -z "${CUSTOM_NODES_SRC:-}" ] || [ ! -d "$CUSTOM_NODES_SRC" ]; then
        log_warn "CUSTOM_NODES_SRC not set or missing; skipping pinned nodes"
        return
    fi

    local target_root="$BASE_DIR/custom_nodes"
    mkdir -p "$target_root"

    shopt -s nullglob
    for src in "$CUSTOM_NODES_SRC"/*/; do
        local name
        name=$(basename "$src")
        local target="$target_root/$name"

        if [ -L "$target" ] && [ "$(readlink -f "$target")" = "$(readlink -f "$src")" ]; then
            log_debug "$name already pinned to current revision"
            continue
        fi

        # Replace whatever's there — pinned nodes are authoritative.
        # Real directories from prior Manager installs get nuked; data lives
        # under models/ and user/, not inside the node source tree.
        rm -rf "$target"
        ln -s "${src%/}" "$target"
        log_info "Pinned $name -> ${src%/}"
    done
    shopt -u nullglob
}

# Install Python dependencies for every persisted custom node.
# Runs on every launch so that nodes added since the last venv wipe
# (or installed manually into $BASE_DIR/custom_nodes) get their deps.
install_custom_node_deps() {
    log_section "Installing custom node dependencies"

    local nodes_dir="$BASE_DIR/custom_nodes"
    if [ ! -d "$nodes_dir" ]; then
        log_debug "No custom_nodes directory at $nodes_dir, skipping"
        return
    fi

    local state_dir="$COMFY_VENV/.custom-node-deps"
    mkdir -p "$state_dir" || return 1
    local node_path
    shopt -s nullglob
    for node_path in "$nodes_dir"/*/; do
        local node_name
        node_name=$(basename "$node_path")

        # Skip the bundled nodes — their deps are covered by the base install.
        case "$node_name" in
            ComfyUI-Manager|model_downloader) continue ;;
        esac

        local stamp="$state_dir/$node_name" fingerprint installed=true
        local inputs=()
        [ -f "$node_path/requirements.txt" ] && inputs+=(requirements.txt)
        [ -f "$node_path/install.py" ] && inputs+=(install.py)
        if (( ${#inputs[@]} == 0 )); then
            rm -f "$stamp"
            continue
        fi

        # Nix repins change the physical path. Manual Git updates change HEAD.
        fingerprint=$(
            cd "$node_path" && pwd -P &&
                { git rev-parse --verify HEAD 2>/dev/null || true; } &&
                sha256sum -- "${inputs[@]}"
        ) || fingerprint=""
        local installer_env=()
        if [[ "$node_name" == ComfyUI-Impact-Pack ]]; then
            installer_env=("COMFYUI_PATH=$CODE_DIR" "COMFYUI_MODEL_PATH=$BASE_DIR/models")
            if [[ -n "$fingerprint" ]]; then
                fingerprint+=$'\n'"COMFYUI_MODEL_PATH=$BASE_DIR/models"
            fi
        fi
        if [[ -n "$fingerprint" && -f "$stamp" && "$(<"$stamp")" == "$fingerprint" ]]; then
            continue
        fi
        rm -f "$stamp"

        if [ -f "$node_path/requirements.txt" ]; then
            log_info "Installing requirements for $node_name"
            local requirements="$node_path/requirements.txt"
            # Impact Pack uses an unpinned Git URL. Reuse SAM2 only when
            # its installed source matches the revision we have verified.
            if [[ "$node_name" == ComfyUI-Impact-Pack ]] &&
                "$COMFY_VENV/bin/python" -c '
import json
from importlib.metadata import distribution, PackageNotFoundError

try:
    source = json.loads(distribution("SAM-2").read_text("direct_url.json") or "{}")
except (PackageNotFoundError, ValueError):
    raise SystemExit(1)
raise SystemExit(not (
    source.get("url") == "https://github.com/facebookresearch/sam2"
    and source.get("vcs_info", {}).get("commit_id") == "2b90b9f5ceec907a1c18123530e92e794ad901a4"
))
'; then
                "$COMFY_VENV/bin/pip" install -r /dev/stdin < <(
                    sed '/^git+https:\/\/github\.com\/facebookresearch\/sam2[[:space:]]*$/d' "$requirements"
                ) || { installed=false; log_warn "Failed to install requirements for $node_name"; }
            else
                "$COMFY_VENV/bin/pip" install -r "$requirements" \
                    || { installed=false; log_warn "Failed to install requirements for $node_name"; }
            fi
        fi

        if [ -f "$node_path/install.py" ]; then
            log_info "Running install.py for $node_name"
            (cd "$node_path" && env "${installer_env[@]}" "$COMFY_VENV/bin/python" install.py) \
                || { installed=false; log_warn "install.py failed for $node_name"; }
        fi
        if [[ "$installed" == true && -n "$fingerprint" ]]; then
            local pending
            pending=$(mktemp "$state_dir/.pending.XXXXXXXX") || return 1
            printf '%s\n' "$fingerprint" > "$pending" && mv -f "$pending" "$stamp"
        fi
    done
    shopt -u nullglob
}

# Setup persistence scripts
setup_persistence_scripts() {
    log_section "Setting up persistence scripts"
    
    # Copy our persistence scripts to ensure directory paths are persistent
    cp -f "$PERSISTENCE_SCRIPT" "$CODE_DIR/persistent.py" 2>/dev/null || true
    cp -f "$PERSISTENCE_MAIN_SCRIPT" "$CODE_DIR/persistent_main.py" 2>/dev/null || true
    chmod +x "$CODE_DIR/persistent.py"
    chmod +x "$CODE_DIR/persistent_main.py"
    
    log_info "Persistence scripts installed"
}

# Main installation function
install_all() {
    create_directories
    install_comfyui
    install_pinned_custom_nodes
    install_comfyui_manager
    install_model_downloader
    setup_venv
    local requirements="$CODE_DIR/requirements.txt"
    local stamp="$COMFY_VENV/.comfy-requirements"
    local fingerprint
    fingerprint=$(sha256sum < "$requirements") || return 1
    if [[ ! -f "$stamp" || "$(<"$stamp")" != "$fingerprint" ]]; then
        log_info "Installing requirements for ComfyUI $COMFY_VERSION"
        "$COMFY_VENV/bin/python" -m pip install -r "$requirements" || return 1
        printf '%s\n' "$fingerprint" > "$stamp" || return 1
    fi
    install_custom_node_deps
    setup_persistence_scripts
    
    # Now set up the actual symlinks
    source "$SCRIPT_DIR/persistence.sh"
    setup_persistence
    
    log_section "Installation complete"
    log_info "ComfyUI $COMFY_VERSION has been successfully installed"
}
