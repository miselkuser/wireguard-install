#!/bin/bash
set -euo pipefail
umask 077
# Lightweight WireGuard installer and one-client generator.
# Supports Debian/Ubuntu/Fedora/CentOS/RHEL/Alma/Rocky/Amazon Linux/Arch.

WG_IFACE="${WG_IFACE:-wg0}"
WG_CONF="/etc/wireguard/${WG_IFACE}.conf"
WG_CLIENT_DIR="/etc/wireguard/clients"
WG_PORT="${WG_PORT:-51820}"
CLIENT_ALLOWED_IPS="0.0.0.0/0"
WG_KEY_DIR="/etc/wireguard/keys"
SERVER_PRIV_FILE="$WG_KEY_DIR/server.key"
SERVER_PUB_FILE="$WG_KEY_DIR/server.pub"
SUBNET_CHOICE=""
CLIENT_DNS_DEFAULT="1.1.1.1"
CLIENT_DNS="$CLIENT_DNS_DEFAULT"
WG_MTU_DEFAULT="1420"
WG_MTU="$WG_MTU_DEFAULT"
ISOLATE_PEERS="n"
export DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"

# Default subnet choice values (similar to the OpenVPN script presets)
function set_vpn_subnet() {
	case "$1" in
	2)
		VPN_IPV4_NETWORK="10.9.0.0"
		VPN_IPV4_NETMASK="255.255.255.0"
		VPN_IPV4_CIDR="10.9.0.0/24"
		VPN_IPV4_GW="10.9.0.1"
		;;
	3)
		VPN_IPV4_NETWORK="192.168.100.0"
		VPN_IPV4_NETMASK="255.255.255.0"
		VPN_IPV4_CIDR="192.168.100.0/24"
		VPN_IPV4_GW="192.168.100.1"
		;;
	*)
		VPN_IPV4_NETWORK="10.8.0.0"
		VPN_IPV4_NETMASK="255.255.255.0"
		VPN_IPV4_CIDR="10.8.0.0/24"
		VPN_IPV4_GW="10.8.0.1"
		;;
	esac
}

function ensure_subnet_available() {
	local in_use=0
	while read -r route _; do
		if [[ $route == "$VPN_IPV4_CIDR" ]]; then
			in_use=1
			break
		fi
	done < <(ip -4 route show | awk '{print $1}')
	if [[ $in_use -eq 1 ]]; then
		echo "Selected subnet $VPN_IPV4_CIDR is already present on this host. Pick another subnet to avoid conflicts."
		return 1
	fi
	return 0
}

set_vpn_subnet 1

function load_existing_network() {
	if [[ -f "$WG_CONF" ]]; then
		local addr line
		line=$(grep -m1 '^Address' "$WG_CONF" || true)
		addr=$(echo "$line" | awk '{print $3}')
		if [[ -n $addr ]]; then
			VPN_IPV4_GW=${addr%%/*}
			IFS=./ read -r o1 o2 o3 o4 prefix <<<"${addr//\//.}"
			VPN_IPV4_NETWORK="$o1.$o2.$o3.0"
			VPN_IPV4_NETMASK="255.255.255.0"
			VPN_IPV4_CIDR="$VPN_IPV4_NETWORK/$prefix"
		fi
	fi
}

function require_root() {
	if [[ $EUID -ne 0 ]]; then
		echo "This installer must be run as root."
		exit 1
	fi
}

function detect_os() {
	if [[ -e /etc/debian_version ]]; then
		OS_FAMILY="debian"
		return
	fi
	if [[ -e /etc/arch-release ]]; then
		OS_FAMILY="arch"
		return
	fi
	if [[ -e /etc/os-release ]]; then
		. /etc/os-release
		local like id_line
		like=" ${ID_LIKE:-} "
		id_line=" ${ID:-} "
		if [[ $id_line == *"amzn"* || $id_line == *"amzn2023"* ]]; then
			OS_FAMILY="rhel"
		elif [[ $like == *"rhel"* || $like == *"fedora"* || $like == *"centos"* || $like == *"almalinux"* || $like == *"rocky"* || $like == *"ol"* ]]; then
			OS_FAMILY="rhel"
		fi
	fi

	if [[ -z ${OS_FAMILY:-} ]]; then
		echo "Unsupported distribution."
		exit 1
	fi
}

function install_wireguard() {
	if [[ $OS_FAMILY == "debian" ]]; then
		apt-get update
		apt-get install -y wireguard qrencode iptables
	elif [[ $OS_FAMILY == "arch" ]]; then
		pacman --noconfirm -Sy wireguard-tools qrencode iptables
	else
		# RHEL-like
		if command -v dnf >/dev/null 2>&1; then
			dnf install -y epel-release >/dev/null 2>&1 || true
			dnf install -y wireguard-tools qrencode iptables
		else
			yum install -y epel-release >/dev/null 2>&1 || true
			yum install -y wireguard-tools qrencode iptables
		fi
	fi
}

function detect_default_interface() {
	NIC=$(ip -4 route ls | awk '/default/ {print $5; exit}')
	if [[ -z $NIC ]]; then
		echo "Unable to detect default network interface."
		exit 1
	fi
}

function warn_managed_firewall() {
	local firewalld_active=0
	local ufw_active=0
	if systemctl is-active --quiet firewalld 2>/dev/null; then
		firewalld_active=1
	fi
	if command -v ufw >/dev/null 2>&1; then
		local ufw_status
		ufw_status=$(ufw status 2>/dev/null || true)
		if [[ $ufw_status == *"Status: active"* ]]; then
			ufw_active=1
		fi
	fi
	if [[ $firewalld_active -eq 1 || $ufw_active -eq 1 ]]; then
		local choice=""
		until [[ $choice =~ ^[yn]$ ]]; do
			read -rp "firewalld/ufw is active; this script adds iptables rules directly. Continue? [y/n]: " -e -i n choice
		done
		if [[ $choice == "n" ]]; then
			echo "Aborting to avoid firewall conflicts."
			exit 1
		fi
	fi
}

function prompt_settings() {
	SUBNET_CHOICE=""
	echo "WireGuard installer"
	echo "-------------------"
	# Subnet selection
	while true; do
		echo "Choose the private subnet to use for VPN clients:"
		echo "  1) 10.8.0.0/24 (default)"
		echo "  2) 10.9.0.0/24"
		echo "  3) 192.168.100.0/24"
		until [[ $SUBNET_CHOICE =~ ^[1-3]$ ]]; do
			read -rp "Subnet choice [1-3]: " -e -i 1 SUBNET_CHOICE
		done
		set_vpn_subnet "$SUBNET_CHOICE"
		if ensure_subnet_available; then
			break
		fi
		SUBNET_CHOICE=""
	done

	choose_client_allowed_ips

	# Port
	read -rp "WireGuard listen port: " -e -i "$WG_PORT" WG_PORT

	# MTU (optional)
	read -rp "WireGuard MTU (blank for default $WG_MTU_DEFAULT): " -e WG_MTU_INPUT
	if [[ -n ${WG_MTU_INPUT:-} ]]; then
		WG_MTU="$WG_MTU_INPUT"
	else
		WG_MTU="$WG_MTU_DEFAULT"
	fi

	# Client name
	read -rp "Client name: " -e -i "client" CLIENT_NAME

	# Endpoint
	DEFAULT_ENDPOINT=$(curl -4 -fsS https://api.ipify.org || true)
	read -rp "Public endpoint (IP or hostname): " -e -i "$DEFAULT_ENDPOINT" ENDPOINT

	# Client DNS
	read -rp "Client DNS server: " -e -i "$CLIENT_DNS_DEFAULT" CLIENT_DNS

	# Peer isolation
	local isolation_choice=""
	until [[ $isolation_choice =~ (y|n) ]]; do
		read -rp "Block traffic between VPN clients (isolate peers)? [y/n]: " -e -i n isolation_choice
	done
	ISOLATE_PEERS="$isolation_choice"
}

function enable_ip_forwarding() {
	echo 'net.ipv4.ip_forward=1' >/etc/sysctl.d/99-wireguard.conf
	sysctl --system >/dev/null
}

function load_or_create_server_keys() {
	mkdir -p "$WG_KEY_DIR"
	if [[ -f "$SERVER_PRIV_FILE" && -f "$SERVER_PUB_FILE" ]]; then
		SERVER_PRIV_KEY=$(cat "$SERVER_PRIV_FILE")
		SERVER_PUB_KEY=$(cat "$SERVER_PUB_FILE")
	else
		SERVER_PRIV_KEY=$(wg genkey)
		SERVER_PUB_KEY=$(echo "$SERVER_PRIV_KEY" | wg pubkey)
		echo "$SERVER_PRIV_KEY" >"$SERVER_PRIV_FILE"
		echo "$SERVER_PUB_KEY" >"$SERVER_PUB_FILE"
		chmod 600 "$SERVER_PRIV_FILE" "$SERVER_PUB_FILE"
	fi
}

function generate_client_keys() {
	mkdir -p "$WG_KEY_DIR"
	CLIENT_PRIV_KEY=$(wg genkey)
	CLIENT_PUB_KEY=$(echo "$CLIENT_PRIV_KEY" | wg pubkey)
	CLIENT_PSK=$(wg genpsk)
	echo "$CLIENT_PRIV_KEY" >"$WG_KEY_DIR/${CLIENT_NAME}.key"
	echo "$CLIENT_PUB_KEY" >"$WG_KEY_DIR/${CLIENT_NAME}.pub"
	echo "$CLIENT_PSK" >"$WG_KEY_DIR/${CLIENT_NAME}.psk"
	chmod 600 "$WG_KEY_DIR/${CLIENT_NAME}.key" "$WG_KEY_DIR/${CLIENT_NAME}.pub" "$WG_KEY_DIR/${CLIENT_NAME}.psk"
}

function next_client_ip() {
	# First client gets the .2 address
	local last_octet
	last_octet=$(echo "$VPN_IPV4_GW" | awk -F. '{print $4}')
	last_octet=$((last_octet + 1))
	CLIENT_IPV4=$(echo "$VPN_IPV4_GW" | awk -F. -v lo="$last_octet" '{printf "%s.%s.%s.%s", $1,$2,$3,lo}')
}

function write_server_config() {
	mkdir -p /etc/wireguard
	local post_up post_down
	local isolate_cleanup="iptables -D FORWARD -i $WG_IFACE -o $WG_IFACE -j DROP 2>/dev/null || true"
	post_up="$isolate_cleanup; iptables -t nat -A POSTROUTING -s $VPN_IPV4_CIDR -o $NIC -j MASQUERADE; iptables -A FORWARD -i $WG_IFACE -j ACCEPT; iptables -A FORWARD -i $NIC -o $WG_IFACE -j ACCEPT"
	post_down="iptables -t nat -D POSTROUTING -s $VPN_IPV4_CIDR -o $NIC -j MASQUERADE; iptables -D FORWARD -i $WG_IFACE -j ACCEPT; iptables -D FORWARD -i $NIC -o $WG_IFACE -j ACCEPT"
	if [[ $ISOLATE_PEERS == "y" ]]; then
		post_up="$isolate_cleanup; iptables -I FORWARD -i $WG_IFACE -o $WG_IFACE -j DROP; $post_up"
		post_down="iptables -D FORWARD -i $WG_IFACE -o $WG_IFACE -j DROP; $post_down"
	fi
	cat >"$WG_CONF" <<EOF
[Interface]
Address = $VPN_IPV4_GW/24
ListenPort = $WG_PORT
PrivateKey = $SERVER_PRIV_KEY
SaveConfig = false
MTU = $WG_MTU
PostUp = $post_up
PostDown = $post_down

[Peer]
PublicKey = $CLIENT_PUB_KEY
PresharedKey = $CLIENT_PSK
AllowedIPs = $CLIENT_IPV4/32
EOF
	chmod 600 "$WG_CONF"
}

function write_client_config() {
	mkdir -p "$WG_CLIENT_DIR"
	CLIENT_CONF="$WG_CLIENT_DIR/${CLIENT_NAME}.conf"
cat >"$CLIENT_CONF" <<EOF
[Interface]
PrivateKey = $CLIENT_PRIV_KEY
Address = $CLIENT_IPV4/32
DNS = $CLIENT_DNS
MTU = $WG_MTU

[Peer]
PublicKey = $SERVER_PUB_KEY
PresharedKey = $CLIENT_PSK
AllowedIPs = $CLIENT_ALLOWED_IPS
Endpoint = ${ENDPOINT}:${WG_PORT}
PersistentKeepalive = 25
EOF
	chmod 600 "$CLIENT_CONF"
}

function enable_service() {
	systemctl enable --now "wg-quick@${WG_IFACE}"
}

function print_summary() {
	echo ""
	echo "WireGuard server configured."
	echo "Server config: $WG_CONF"
	echo "Client config: $WG_CLIENT_DIR/${CLIENT_NAME}.conf"
	if command -v qrencode >/dev/null 2>&1; then
		echo ""
		echo "Client config QR (for mobile import):"
		qrencode -t ansiutf8 <"$WG_CLIENT_DIR/${CLIENT_NAME}.conf"
	fi
}

function choose_client_allowed_ips() {
	local default_split="n"
	if [[ $CLIENT_ALLOWED_IPS == "$VPN_IPV4_CIDR" ]]; then
		default_split="y"
	fi
	local choice=""
	until [[ $choice =~ (y|n) ]]; do
		read -rp "Enable split tunneling (AllowedIPs = $VPN_IPV4_CIDR instead of 0.0.0.0/0)? [y/n]: " -e -i "$default_split" choice
	done
	if [[ $choice == "y" ]]; then
		CLIENT_ALLOWED_IPS="$VPN_IPV4_CIDR"
	else
		CLIENT_ALLOWED_IPS="0.0.0.0/0"
	fi
}

function next_client_ip_existing() {
	local max_octet=1
	if [[ -f "$WG_CONF" ]]; then
		while read -r ip; do
			ip=${ip%%/*}
			oct=$(echo "$ip" | awk -F. '{print $4}')
			if [[ $oct -gt $max_octet ]]; then
				max_octet=$oct
			fi
		done < <(awk '/^AllowedIPs/ {print $3}' "$WG_CONF")
	fi
	local next=$((max_octet + 1))
	local base
	base=$(echo "$VPN_IPV4_GW" | awk -F. '{printf "%s.%s.%s.", $1,$2,$3}')
	CLIENT_IPV4="${base}${next}"
}

function add_client() {
	load_existing_network
	load_or_create_server_keys
	choose_client_allowed_ips
	local default_endpoint=""
	CLIENT_DNS="$CLIENT_DNS_DEFAULT"
	WG_MTU=$(awk '/^MTU/ {print $3; exit}' "$WG_CONF" 2>/dev/null || echo "$WG_MTU_DEFAULT")
	if ls "$WG_CLIENT_DIR"/*.conf >/dev/null 2>&1; then
		default_endpoint=$(awk '/^Endpoint/ {print $3; exit}' "$WG_CLIENT_DIR"/*.conf 2>/dev/null || true)
		default_endpoint=${default_endpoint%:*}
		CLIENT_DNS=$(awk '/^DNS/ {print $3; exit}' "$WG_CLIENT_DIR"/*.conf 2>/dev/null || echo "$CLIENT_DNS_DEFAULT")
	fi
	read -rp "Client name: " -e -i "client" CLIENT_NAME
	read -rp "Public endpoint (IP or hostname): " -e -i "$default_endpoint" ENDPOINT
	read -rp "Client DNS server: " -e -i "$CLIENT_DNS" CLIENT_DNS
	read -rp "WireGuard MTU (blank for default $WG_MTU_DEFAULT): " -e WG_MTU_INPUT
	if [[ -n ${WG_MTU_INPUT:-} ]]; then
		WG_MTU="$WG_MTU_INPUT"
	fi
	generate_client_keys
	next_client_ip_existing
	CLIENT_CONF="$WG_CLIENT_DIR/${CLIENT_NAME}.conf"

	cat >>"$WG_CONF" <<EOF

[Peer]
PublicKey = $CLIENT_PUB_KEY
PresharedKey = $CLIENT_PSK
AllowedIPs = $CLIENT_IPV4/32
EOF

	write_client_config
	systemctl restart "wg-quick@${WG_IFACE}"
	print_summary
	exit 0
}

function remove_wireguard() {
	read -rp "Do you really want to remove WireGuard and its configs? [y/n]: " -e -i n REMOVE_WG
	if [[ $REMOVE_WG != "y" ]]; then
		echo "Removal aborted."
		exit 0
	fi
	# Stop and disable wg-quick service and bring interface down if present
	systemctl disable --now "wg-quick@${WG_IFACE}" 2>/dev/null || true
	wg-quick down "$WG_IFACE" 2>/dev/null || true
	ip link delete "$WG_IFACE" 2>/dev/null || true
	rm -rf /etc/wireguard
	case $OS_FAMILY in
	debian)
		apt-get purge -y wireguard qrencode >/dev/null 2>&1 || true
		apt-get autoremove -y >/dev/null 2>&1 || true
		;;
	arch)
		pacman --noconfirm -Rns wireguard-tools qrencode >/dev/null 2>&1 || true
		;;
	rhel)
		if command -v dnf >/dev/null 2>&1; then
			dnf remove -y wireguard-tools qrencode >/dev/null 2>&1 || true
		else
			yum remove -y wireguard-tools qrencode >/dev/null 2>&1 || true
		fi
		;;
	esac
	echo "WireGuard configuration removed."
	exit 0
}

function manage_menu() {
	echo "WireGuard appears to be already installed (found $WG_CONF)."
	echo "What do you want to do?"
	echo "  1) Add a new client"
	echo "  2) Remove WireGuard"
	echo "  3) Exit"
	local MENU_OPTION=""
	until [[ $MENU_OPTION =~ ^[1-3]$ ]]; do
		read -rp "Select an option [1-3]: " MENU_OPTION
	done
	case $MENU_OPTION in
	1)
		add_client
		;;
	2)
		remove_wireguard
		;;
	3)
		exit 0
		;;
	esac
}

require_root
detect_os
detect_default_interface
warn_managed_firewall

if [[ -f "$WG_CONF" ]]; then
	manage_menu
fi

prompt_settings
install_wireguard
enable_ip_forwarding
load_or_create_server_keys
generate_client_keys
next_client_ip
write_server_config
write_client_config
enable_service
print_summary
