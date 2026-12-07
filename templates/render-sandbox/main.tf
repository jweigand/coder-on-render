terraform {
  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.0"
    }
  }
}

# One Coder workspace = one Render Sandbox (Firecracker microVM).
#   start  -> create the sandbox if needed (or resume it) and start the agent
#   stop   -> suspend it: files kept, no compute billed
#   delete -> terminate it
# The agent dials out to CODER_ACCESS_URL, so the sandbox needs no public URL or SSH.

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

data "coder_parameter" "plan" {
  name         = "plan"
  display_name = "Size"
  description  = "Fixed when the sandbox is first created."
  type         = "string"
  default      = "2c-4g"
  mutable      = false
  option {
    name  = "1 CPU, 2 GB"
    value = "1c-2g"
  }
  option {
    name  = "2 CPU, 4 GB"
    value = "2c-4g"
  }
  option {
    name  = "4 CPU, 8 GB"
    value = "4c-8g"
  }
  option {
    name  = "8 CPU, 16 GB"
    value = "8c-16g"
  }
}

variable "sandbox_image" {
  description = "Imported sandbox image name or ID (render sandbox-groups images import). Empty = Render's Debian 12 base image."
  type        = string
  default     = ""
}

locals {
  sandbox_name = "coder-${data.coder_workspace.me.id}"
  script       = "${path.module}/render-sandbox.sh"
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"
  dir  = "/root" # sandbox commands run as root

  startup_script = <<-EOT
    set -e
    git config --global user.name  "${coalesce(data.coder_workspace_owner.me.full_name, data.coder_workspace_owner.me.name)}" || true
    git config --global user.email "${data.coder_workspace_owner.me.email}" || true
  EOT

  metadata {
    display_name = "CPU"
    key          = "cpu"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Memory"
    key          = "mem"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }
  metadata {
    display_name = "Disk"
    key          = "disk"
    script       = "coder stat disk --path /root"
    interval     = 60
    timeout      = 1
  }
}

# Lives as long as the workspace; terminates the sandbox when the workspace is deleted.
resource "terraform_data" "sandbox" {
  input = { name = local.sandbox_name, script = local.script }

  provisioner "local-exec" {
    when    = destroy
    command = "bash '${self.input.script}' delete '${self.input.name}'"
  }
}

# Exists only while the workspace is started; destroying it on stop suspends the sandbox.
resource "terraform_data" "running" {
  count            = data.coder_workspace.me.start_count
  depends_on       = [terraform_data.sandbox]
  triggers_replace = [coder_agent.main.id]
  input            = { name = local.sandbox_name, script = local.script }

  provisioner "local-exec" {
    command = "bash '${local.script}' start '${local.sandbox_name}'"
    environment = {
      SANDBOX_PLAN      = data.coder_parameter.plan.value
      SANDBOX_IMAGE     = var.sandbox_image
      CODER_AGENT_TOKEN = coder_agent.main.token
      CODER_INIT_SCRIPT = coder_agent.main.init_script
    }
  }

  provisioner "local-exec" {
    when    = destroy
    command = "bash '${self.input.script}' suspend '${self.input.name}'"
  }
}

resource "coder_metadata" "sandbox" {
  count       = data.coder_workspace.me.start_count
  resource_id = terraform_data.running[0].id
  item {
    key   = "sandbox name"
    value = local.sandbox_name
  }
  item {
    key   = "size"
    value = data.coder_parameter.plan.value
  }
}
