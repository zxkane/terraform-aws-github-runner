locals {
  environment = "gh-runner"
  aws_region  = "us-east-1"

  # Tags applied to every runner EC2 instance. Intentionally project-agnostic —
  # this fleet is shared across multiple projects, and per-project usage is tracked
  # via CloudWatch Logs Insights against the webhook lambda log (see AGENTS.md
  # "按项目追踪 runner 用量"), not EC2 tags. A single runner instance handles jobs
  # from many repos in its lifetime, so a Project tag here would be misleading.
  runner_ec2_tags = {
    ManagedBy   = "github-actions-runner"
    SharedInfra = "true"
  }

  # 60 GB encrypted gp3 root volume — shared by both fleets.
  block_device_mappings = [{
    device_name = "/dev/sda1"
    volume_size = 60
    volume_type = "gp3"
    encrypted   = true
  }]

  # Common runner config shared by both fleets. Per-fleet overrides applied below.
  common_runner_config = {
    runner_os                       = "linux"
    runner_run_as                   = "ubuntu"
    enable_userdata                 = false
    enable_runner_binaries_syncer   = false
    enable_organization_runners     = false
    enable_ephemeral_runners        = false
    enable_ssm_on_runners           = true
    create_service_linked_role_spot = true
    delay_webhook_event             = 30
    enable_job_queued_check         = false
    minimum_running_time_in_minutes = 15
    scale_down_schedule_expression  = "cron(* * * * ? *)"
    instance_target_capacity_type   = "spot"
    instance_allocation_strategy    = "price-capacity-optimized"
    block_device_mappings           = local.block_device_mappings
    runner_ec2_tags                 = local.runner_ec2_tags
    job_retry = {
      enable           = true
      max_attempts     = 1
      delay_in_seconds = 180
    }
  }

  # ─── Windows fleet (option A: Amazon's Windows AMI + boot-time install) ───
  # No baked image: the module's user-data.ps1 installs Chocolatey, git, AWS CLI
  # and the CloudWatch agent, copies the runner from the binaries-syncer bucket,
  # then runs this post-install step before the runner registers. It adds
  # PowerShell 7 and the MSVC toolchain + Windows SDK that `*-pc-windows-msvc`
  # builds (Rust, C++, node-gyp) link against. Language toolchains such as
  # rustup stay in the workflows, as on the Linux fleets.
  #
  # The Build Tools bootstrapper's Authenticode signature is checked before it
  # runs. A failure only warns: the runner still registers and its jobs fail
  # loudly, with C:\UserData.log shipped to CloudWatch, instead of the instance
  # dying silently before registration.
  windows_userdata_post_install = <<-EOT
    # Windows Server ships only Windows PowerShell 5.1, but `shell: pwsh` steps
    # (the Actions default on Windows) need PowerShell 7.
    Write-Host "Installing PowerShell 7"
    choco install powershell-core -y --no-progress
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "PowerShell 7 install failed with exit code $LASTEXITCODE"
    }
    # An ephemeral runner starts inside this process and inherits its PATH,
    # which predates the install; reload it so the runner can find pwsh. (A
    # persistent runner starts from a scheduled task and reads the registry.)
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")

    Write-Host "Installing Visual Studio 2022 Build Tools (VCTools workload)"
    try {
      $vsBootstrapper = Join-Path $env:TEMP "vs_buildtools.exe"
      Invoke-WebRequest -Uri "https://aka.ms/vs/17/release/vs_buildtools.exe" -OutFile $vsBootstrapper -UseBasicParsing
      $signature = Get-AuthenticodeSignature -FilePath $vsBootstrapper
      if ($signature.Status -ne "Valid" -or $signature.SignerCertificate.Subject -notmatch "O=Microsoft Corporation") {
        throw "vs_buildtools.exe signature is not a valid Microsoft signature: $($signature.Status)"
      }
      $vsArgs = @("--quiet", "--wait", "--norestart", "--nocache", "--add", "Microsoft.VisualStudio.Workload.VCTools", "--includeRecommended")
      $vsInstall = Start-Process -FilePath $vsBootstrapper -ArgumentList $vsArgs -Wait -PassThru
      if ($vsInstall.ExitCode -notin @(0, 3010)) {
        throw "vs_buildtools.exe exited with $($vsInstall.ExitCode)"
      }
      Remove-Item $vsBootstrapper -Force
      Write-Host "Visual Studio Build Tools installed"
    } catch {
      Write-Warning "Visual Studio Build Tools install failed: $_"
    }
  EOT

  windows_runner_config = merge(local.common_runner_config, {
    runner_os           = "windows"
    runner_architecture = "x64"
    # start-runner.ps1 creates this local account, adds it to Administrators,
    # disables UAC and runs the runner task at the highest run level. That is an
    # approved exception to the baseline's no-Administrator rule; see AGENTS.md
    # "Windows fleet".
    runner_run_as       = "runner"
    runner_extra_labels = ["windows", "x64"]
    # Windows license is billed per vCPU, so 2xlarge rather than the amd64
    # fleet's 4xlarge. Several families widen the spot pools.
    instance_types        = ["c7i.2xlarge", "c7a.2xlarge", "m7i.2xlarge", "c6i.2xlarge"]
    runners_maximum_count = 2
    # No `ami`: the module's Windows default applies, the newest Amazon-owned
    # Windows_Server-2022-English-Full-ECS_Optimized-* image, re-resolved on
    # every apply.
    enable_userdata               = true
    enable_runner_binaries_syncer = true
    userdata_post_install         = local.windows_userdata_post_install
    # The scale-down lambda marks an instance that has not registered within
    # the boot time as an orphan and terminates it. Launch to registered runner
    # measured ~8 minutes on 2026-12-15 (Windows boot, Chocolatey, PowerShell 7,
    # Build Tools); 25 leaves room for a slow download.
    runner_boot_time_in_minutes = 25
    # Job retry re-checks a queued job after the delay and launches another
    # runner if it is still queued. The Linux fleets' 180 s is shorter than a
    # Windows cold start, so every cold start launched a second instance; 900
    # (the module's maximum) is past launch plus the 30 s webhook delay.
    job_retry = {
      enable           = true
      max_attempts     = 1
      delay_in_seconds = 900
    }
    # Measured from launch, not from the last job. At 15 the instance would be
    # reclaimed as soon as its first job ends, so every job would pay the cold
    # start; 60 keeps it around for a burst of pushes.
    minimum_running_time_in_minutes = 60
    block_device_mappings = [{
      device_name = "/dev/sda1"
      volume_size = 100
      volume_type = "gp3"
      encrypted   = true
    }]
  })

  # Release builds get a fresh instance per job, so nothing a pull request ran
  # on the persistent windows-x64 hosts can reach a published binary.
  # Ephemeral runners register with JIT config and run inside user data, which
  # EC2Launch v2 runs as the built-in local Administrator. Default labels are
  # off, so a release runner carries only these two labels: it never takes a
  # [self-hosted, windows, x64] job, and a persistent runner never takes a
  # release job.
  windows_release_runner_config = merge(local.windows_runner_config, {
    enable_ephemeral_runners      = true
    runner_disable_default_labels = true
    runner_extra_labels           = ["self-hosted", "windows-x64-release"]
    runners_maximum_count         = 1
    # Only reclaims an instance whose job was cancelled before it registered.
    minimum_running_time_in_minutes = 20
  })
}

resource "random_id" "webhook_secret" {
  byte_length = 20
}

data "aws_caller_identity" "current" {}

# ─── Multi-architecture GitHub Actions Runners ───
# arm64 fleet  → c8g (Graviton4)         — general CI workloads
# amd64 fleet  → c7a / c7i / m7a         — GPU container image builds (no GPU on the runner itself)
# windows-x64  → c7i / c7a / m7i / c6i   — Windows-native builds and tests (MSVC)
# windows-x64-release → same, ephemeral  — release builds, one fresh instance per job
#
# Jobs route by GitHub label (`linux` + `arm64` / `x64`, or `windows` + `x64`).
# exactMatch=true on each matcher prevents cross-routing between fleets.
module "runners" {
  source = "../../modules/multi-runner"

  aws_region = local.aws_region
  vpc_id     = var.vpc_id
  subnet_ids = var.subnet_ids
  prefix     = local.environment
  tags = {
    Project = "SharedInfra"
  }

  github_app = {
    key_base64     = var.github_app_key_base64
    id             = var.github_app_id
    webhook_secret = random_id.webhook_secret.hex
  }

  # Read by the dispatcher lambda (REPOSITORY_ALLOW_LIST); see the variable.
  repository_white_list = var.repository_allow_list

  # Enable the few fleet-level CloudWatch metrics the upstream lambdas emit:
  #   GitHubAppRateLimitRemaining (dimensions: AppId)
  #   RetryJob                    (dimensions: Environment, RetryCount)
  #   SpotInterruption*           (only when instance_termination_watcher is on)
  # None of these carry a repository dimension. For per-repo usage, query the
  # webhook lambda log via CloudWatch Logs Insights — see AGENTS.md.
  metrics = {
    enable = true
    metric = {
      enable_github_app_rate_limit    = true
      enable_job_retry                = true
      enable_spot_termination_warning = true
    }
  }

  multi_runner_config = {
    "linux-arm64" = {
      matcherConfig = {
        labelMatchers = [["self-hosted", "linux", "arm64"]]
        exactMatch    = true
      }
      runner_config = merge(local.common_runner_config, {
        runner_architecture   = "arm64"
        runner_extra_labels   = ["linux", "arm64"]
        instance_types        = ["c8g.2xlarge"]
        runners_maximum_count = 10
        ami = {
          id_ssm_parameter_arn = aws_ssm_parameter.runner_ami_active["arm64"].arn
        }
      })
    }

    "linux-amd64" = {
      matcherConfig = {
        labelMatchers = [["self-hosted", "linux", "x64"]]
        exactMatch    = true
      }
      runner_config = merge(local.common_runner_config, {
        runner_architecture = "x64"
        runner_extra_labels = ["linux", "x64"]
        # c7a (AMD EPYC) preferred for cost; c7i / m7a serve as spot-capacity fallbacks.
        instance_types        = ["c7a.4xlarge", "c7i.4xlarge", "m7a.4xlarge"]
        runners_maximum_count = 5
        ami = {
          id_ssm_parameter_arn = aws_ssm_parameter.runner_ami_active["amd64"].arn
        }
      })
    }

    "windows-x64" = {
      matcherConfig = {
        labelMatchers = [["self-hosted", "windows", "x64"]]
        exactMatch    = true
      }
      runner_config = local.windows_runner_config
    }

    "windows-x64-release" = {
      matcherConfig = {
        labelMatchers = [["self-hosted", "windows-x64-release"]]
        exactMatch    = true
      }
      runner_config = local.windows_release_runner_config
    }
  }
}

# ─── Configure GitHub App Webhook ───
module "webhook_github_app" {
  source     = "../../modules/webhook-github-app"
  depends_on = [module.runners]

  github_app = {
    key_base64     = var.github_app_key_base64
    id             = var.github_app_id
    webhook_secret = random_id.webhook_secret.hex
  }
  webhook_endpoint = module.runners.webhook.endpoint
}
