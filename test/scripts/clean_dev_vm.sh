#!/usr/bin/env bash

set -euo pipefail

usage() {
	cat <<'EOF'
Usage: clean_dev_vm.sh VM_NAME [WORK_DIR]

Stop and undefine one flightctl development VM in qemu:///session, remove its
qcow2 overlay, and remove the matching SSH known_hosts entry when available.

WORK_DIR defaults to FLIGHTCTL_DEV_VM_DIR or
~/.local/share/flightctl/dev-vm.
EOF
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
	usage >&2
	exit 2
fi

vm_name="$1"
work_dir="${2:-${FLIGHTCTL_DEV_VM_DIR:-${HOME}/.local/share/flightctl/dev-vm}}"
libvirt_uri="qemu:///session"

if [[ ! "$vm_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
	echo "Invalid VM name: $vm_name" >&2
	exit 2
fi

if ! command -v virsh >/dev/null 2>&1; then
	echo "Error: virsh not found in PATH." >&2
	exit 1
fi

virsh_cmd() {
	virsh -c "$libvirt_uri" "$@"
}

overlay_path="${work_dir%/}/${vm_name}-disk.qcow2"
if [[ "$work_dir" == "/" ]]; then
	overlay_path="/${vm_name}-disk.qcow2"
fi

if ! domain_list="$(virsh_cmd list --all --name 2>/dev/null)"; then
	echo "Error: unable to list VMs in $libvirt_uri." >&2
	exit 1
fi

domain=""
if grep -Fxq -- "$vm_name" <<<"$domain_list"; then
	domain="$vm_name"
elif [[ -f "$overlay_path" ]]; then
	while IFS= read -r candidate; do
		[[ -n "$candidate" ]] || continue
		domain_xml="$(virsh_cmd dumpxml "$candidate" 2>/dev/null)" || continue
		if grep -Fq -- "$overlay_path" <<<"$domain_xml"; then
			domain="$candidate"
			break
		fi
	done <<<"$domain_list"
fi

if [[ -z "$domain" && ! -f "$overlay_path" ]]; then
	echo "No dev VM resources found for $vm_name."
	exit 0
fi

ssh_port=""
if [[ -n "$domain" ]]; then
	echo "Removing VM $vm_name (libvirt domain $domain)."
	domain_xml="$(virsh_cmd dumpxml "$domain")"
	ssh_port="$(grep -oE 'hostfwd=tcp::[0-9]+' <<<"$domain_xml" | head -n 1 | grep -oE '[0-9]+$' || true)"
	state="$(virsh_cmd domstate "$domain")"
	case "${state,,}" in
		"shut off" | shutoff)
			;;
		*)
			echo "Destroying VM domain $domain (state: $state)."
			virsh_cmd destroy "$domain"
			;;
	esac

	if managed_save_list="$(virsh_cmd list --managed-save --name 2>/dev/null)" && grep -Fxq -- "$domain" <<<"$managed_save_list"; then
		echo "Removing managed save for $domain."
		virsh_cmd managedsave-remove "$domain"
	fi

	if virsh_cmd undefine "$domain" --nvram --managed-save --snapshots-metadata 2>/dev/null; then
		:
	elif virsh_cmd undefine "$domain" --managed-save --snapshots-metadata 2>/dev/null; then
		:
	elif virsh_cmd undefine "$domain" --snapshots-metadata --nvram 2>/dev/null; then
		:
	elif virsh_cmd undefine "$domain" --snapshots-metadata 2>/dev/null; then
		:
	elif virsh_cmd undefine "$domain" --managed-save 2>/dev/null; then
		:
	elif virsh_cmd undefine "$domain" --nvram 2>/dev/null; then
		:
	else
		virsh_cmd undefine "$domain"
	fi
	echo "Undefined VM domain $domain."
else
	echo "No libvirt domain found for $vm_name; removing its overlay disk only."
fi

if [[ -f "$overlay_path" ]]; then
	echo "Removing overlay disk $overlay_path."
	rm -f -- "$overlay_path"
fi

known_hosts="${HOME}/.ssh/known_hosts"
if [[ -n "$ssh_port" && -f "$known_hosts" ]] && command -v ssh-keygen >/dev/null 2>&1; then
	ssh-keygen -R "[127.0.0.1]:${ssh_port}" -f "$known_hosts" >/dev/null 2>&1 || true
fi

echo "VM $vm_name deleted."
