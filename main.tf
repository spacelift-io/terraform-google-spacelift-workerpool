locals {
  # Null-safe so a missing URL surfaces as the instance template precondition
  # error below rather than a template interpolation error here.
  worker_comms_url = var.worker_comms_url == null ? "" : var.worker_comms_url
  worker_comms_configuration = join("\n", compact([
    "export SPACELIFT_WORKER_COMMS_PROTOCOL=\"${var.worker_comms_protocol}\"",
    var.worker_comms_protocol == "poll" ? "export SPACELIFT_WORKER_COMMS_URL=\"${local.worker_comms_url}\"" : null,
  ]))

  user_data_head = <<EOF
#!/bin/bash

spacelift() {
set -e
  EOF

  user_data_tail = <<EOF
echo "Starting spacelift worker" >> /var/log/spacelift/info.log

currentArch=$(uname -m)

if [[ "$currentArch" != "x86_64" && "$currentArch" != "aarch64" ]]; then
  echo "Unsupported architecture: $currentArch" >> /var/log/spacelift/error.log
  return 1
fi

# Check if we're connecting to FedRAMP environment by decoding SPACELIFT_TOKEN
fedrampSuffix=""
if [[ -n "$SPACELIFT_TOKEN" ]]; then
  # Decode the base64 token and extract broker endpoint
  decoded_token=$(echo "$SPACELIFT_TOKEN" | base64 -d 2>/dev/null || echo "")
  if [[ -n "$decoded_token" ]]; then
    broker_endpoint=$(echo "$decoded_token" | jq -r '.broker.endpoint' 2>/dev/null || echo "")
    if [[ "$broker_endpoint" == *".fedramp.spacelift.io" ]] || [[ "$broker_endpoint" == *".fedramp.spacelift.dev" ]]; then
      fedrampSuffix="-fedramp"
    fi
  fi
fi

# Canonical names, used when the launcher manifest can't be used.
baseURL="https://downloads.${var.domain_name}/spacelift-launcher$fedrampSuffix"
binaryURL=$(printf "%s-%s" "$baseURL" "$currentArch")
shaSumURL=$(printf "%s-%s_%s" "$baseURL" "$currentArch" "SHA256SUMS")
shaSumSigURL=$(printf "%s-%s_%s" "$baseURL" "$currentArch" "SHA256SUMS.sig")

# The launcher manifest names the commit whose launcher to download, so the
# binary, checksum file and signature always come from the same build. Any
# manifest problem falls back to the canonical names and never stops the boot.
manifestURL="https://downloads.${var.domain_name}/launcher-manifest.json"
manifestPrefix="launcher$fedrampSuffix"
if [[ "$currentArch" == "aarch64" ]]; then
  manifestPrefix="$manifestPrefix-arm64"
fi

echo "Fetching the launcher manifest from $manifestURL" >> /var/log/spacelift/info.log
if manifest=$(curl --fail --silent --show-error --max-time 10 --retry 3 "$manifestURL" 2>>/var/log/spacelift/error.log) &&
  schemaVersion=$(echo "$manifest" | jq -er '.schemaVersion' 2>>/var/log/spacelift/error.log) &&
  launcherCommit=$(echo "$manifest" | jq -er '.sha' 2>>/var/log/spacelift/error.log) &&
  [[ "$schemaVersion" == "1" ]] &&
  [[ "$launcherCommit" =~ ^[0-9a-f]{40}$ ]]; then
  commitURL="https://downloads.${var.domain_name}/$manifestPrefix/$launcherCommit/spacelift-launcher"
  binaryURL="$commitURL"
  shaSumURL="$commitURL"_SHA256SUMS
  shaSumSigURL="$commitURL"_SHA256SUMS.sig
  echo "Using the launcher built from commit $launcherCommit" >> /var/log/spacelift/info.log
else
  echo "The launcher manifest is missing, invalid or has an unknown schemaVersion; falling back to the canonical names" >> /var/log/spacelift/info.log
fi

echo "Downloading Spacelift launcher from $binaryURL" >> /var/log/spacelift/info.log
curl "$binaryURL" --output /usr/bin/spacelift-launcher 2>>/var/log/spacelift/error.log

echo "Importing public GPG key" >> /var/log/spacelift/info.log
curl https://keys.openpgp.org/vks/v1/by-fingerprint/175FD97AD2358EFE02832978E302FB5AA29D88F7 | gpg --import 2>>/var/log/spacelift/error.log

echo "Downloading Spacelift launcher checksum file and signature" >> /var/log/spacelift/info.log
curl "$shaSumURL" --output spacelift-launcher_SHA256SUMS 2>>/var/log/spacelift/error.log
curl "$shaSumSigURL" --output spacelift-launcher_SHA256SUMS.sig 2>>/var/log/spacelift/error.log

echo "Verifying checksum signature..." >> /var/log/spacelift/info.log
gpg --verify spacelift-launcher_SHA256SUMS.sig 1>>/var/log/spacelift/info.log 2>>/var/log/spacelift/error.log

retStatus=$?
if [ $retStatus -eq 0 ]; then
    echo "OK\!" >> /var/log/spacelift/info.log
else
    return $retStatus
fi

CHECKSUM=$(cut -f 1 -d ' ' spacelift-launcher_SHA256SUMS)
rm spacelift-launcher_SHA256SUMS spacelift-launcher_SHA256SUMS.sig
LAUNCHER_SHA=$(sha256sum /usr/bin/spacelift-launcher | cut -f 1 -d ' ')

echo "Verifying launcher binary..." >> /var/log/spacelift/info.log
if [[ "$CHECKSUM" == "$LAUNCHER_SHA" ]]; then
  echo "OK\!" >> /var/log/spacelift/info.log
else
  echo "Checksum and launcher binary hash did not match" >> /var/log/spacelift/error.log
  return 1
fi

echo "Making the Spacelift launcher executable" >> /var/log/spacelift/info.log
chmod 755 /usr/bin/spacelift-launcher 2>>/var/log/spacelift/error.log

echo "Retrieving GCP Instance ID" >> /var/log/spacelift/info.log
export SPACELIFT_METADATA_gcp_instance_id=$(curl "http://metadata.google.internal/computeMetadata/v1/instance/id" -H "Metadata-Flavor: Google")

echo "Retrieving GCP VM Name" >> /var/log/spacelift/info.log
export SPACELIFT_METADATA_gcp_instance_name=$(curl "http://metadata.google.internal/computeMetadata/v1/instance/name" -H "Metadata-Flavor: Google")

echo "Retrieving GCP VM Zone" >> /var/log/spacelift/info.log
export SPACELIFT_METADATA_gcp_zone=$(curl "http://metadata.google.internal/computeMetadata/v1/instance/zone" -H "Metadata-Flavor: Google")

echo "Retrieving GCP VM Machine Type" >> /var/log/spacelift/info.log
export SPACELIFT_METADATA_gcp_machine_type=$(curl "http://metadata.google.internal/computeMetadata/v1/instance/machine-type" -H "Metadata-Flavor: Google")

export SPACELIFT_METADATA_cloud_provider=gcp

# Write environment file for the systemd service.
# Dump the full environment so the launcher inherits everything exported above,
# including vars set via var.configuration (e.g. SPACELIFT_TOKEN, HTTP_PROXY).
mkdir -p /etc/spacelift
env > /etc/spacelift/env
chmod 600 /etc/spacelift/env

cat > /etc/systemd/system/spacelift-launcher.service <<UNIT
[Unit]
Description=Spacelift Launcher
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/spacelift/env
ExecStart=/usr/bin/spacelift-launcher
ExecStopPost=+/bin/sh -c 'sleep 15 && poweroff'
KillMode=control-group
TimeoutStopSec=30
StandardOutput=append:/var/log/spacelift/info.log
StandardError=append:/var/log/spacelift/error.log
Restart=no
UNIT

systemctl daemon-reload
systemctl start spacelift-launcher
echo "Spacelift launcher started as systemd service" >> /var/log/spacelift/info.log
}

if ! spacelift; then
  echo "Setup failed, powering off in 15 seconds" >> /var/log/spacelift/error.log
  sleep 15
  poweroff
fi
  EOF
}

resource "google_compute_instance_template" "spacelift-worker" {
  name_prefix  = "${var.instance_group_base_instance_name}-"
  machine_type = var.machine_type
  region       = var.region
  project      = var.project

  disk {
    source_image = var.image
  }

  network_interface {
    network    = var.network
    subnetwork = var.subnetwork
  }

  service_account {
    email  = var.email
    scopes = var.service_account_scopes
  }

  metadata_startup_script = join("\n", [
    local.user_data_head,
    local.worker_comms_configuration,
    var.configuration,
    local.user_data_tail,
  ])

  scheduling {
    automatic_restart   = false
    on_host_maintenance = "MIGRATE"
  }

  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = var.worker_comms_protocol != "poll" || var.worker_comms_url != null
      error_message = "worker_comms_url must be set when worker_comms_protocol is \"poll\". Use https://app.spacelift.io for EU SaaS, https://app.us.spacelift.io for US SaaS, or the base URL of your self-hosted or FedRAMP Spacelift server."
    }
  }
}

resource "google_compute_instance_group_manager" "spacelift-worker" {
  name = var.instance_group_manager_name

  base_instance_name = var.instance_group_base_instance_name
  zone               = var.zone
  project            = var.project

  version {
    instance_template = google_compute_instance_template.spacelift-worker.id
  }

  target_size = var.size

  update_policy {
    type                  = "PROACTIVE"
    minimal_action        = "REPLACE"
    max_surge_percent     = 20
    max_unavailable_fixed = 2
    replacement_method    = "SUBSTITUTE"
  }
}
