#!/bin/bash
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

set_vpn_subnet 1

function load_existing_network() {
	if [[ -f "$WG_CONF" ]]; then
		local addr line
		line=$(grep -m1 '^Address' "$WG_CONF")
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
	elif [[ -e /etc/arch-release ]]; then
		OS_FAMILY="arch"
	elif [[ -e /etc/system-release ]]; then
		. /etc/os-release
		if [[ $ID == "fedora" || $ID_LIKE == "fedora" || $ID == "amzn" || $ID == "amzn2023" || $ID == "rocky" || $ID == "almalinux" || $ID == "centos" || $ID == "ol" ]]; then
			OS_FAMILY="rhel"
		fi
	fi

	if [[ -z $OS_FAMILY ]]; then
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

function prompt_settings() {
	echo "WireGuard installer"
	echo "-------------------"
	# Subnet selection
	echo "Choose the private subnet to use for VPN clients:"
	echo "  1) 10.8.0.0/24 (default)"
	echo "  2) 10.9.0.0/24"
	echo "  3) 192.168.100.0/24"
	until [[ $SUBNET_CHOICE =~ ^[1-3]$ ]]; do
		read -rp "Subnet choice [1-3]: " -e -i 1 SUBNET_CHOICE
	done
	set_vpn_subnet "$SUBNET_CHOICE"

	choose_client_allowed_ips

	# Port
	read -rp "WireGuard listen port: " -e -i "$WG_PORT" WG_PORT

	# Client name
	read -rp "Client name: " -e -i "client" CLIENT_NAME

	# Endpoint
	DEFAULT_ENDPOINT=$(curl -4 -fsS https://api.ipify.org || true)
	read -rp "Public endpoint (IP or hostname): " -e -i "$DEFAULT_ENDPOINT" ENDPOINT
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
	cat >"$WG_CONF" <<EOF
[Interface]
Address = $VPN_IPV4_GW/24
ListenPort = $WG_PORT
PrivateKey = $SERVER_PRIV_KEY
SaveConfig = false
PostUp = iptables -t nat -A POSTROUTING -s $VPN_IPV4_CIDR -o $NIC -j MASQUERADE; iptables -A FORWARD -i $WG_IFACE -j ACCEPT; iptables -A FORWARD -i $NIC -o $WG_IFACE -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s $VPN_IPV4_CIDR -o $NIC -j MASQUERADE; iptables -D FORWARD -i $WG_IFACE -j ACCEPT; iptables -D FORWARD -i $NIC -o $WG_IFACE -j ACCEPT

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
DNS = 1.1.1.1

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
		done < <(grep '^AllowedIPs' "$WG_CONF" | awk '{print $3}')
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
	if ls "$WG_CLIENT_DIR"/*.conf >/dev/null 2>&1; then
		default_endpoint=$(grep -h '^Endpoint' "$WG_CLIENT_DIR"/*.conf | head -1 | awk '{print $3}')
		default_endpoint=${default_endpoint%:*}
	fi
	read -rp "Client name: " -e -i "client" CLIENT_NAME
	read -rp "Public endpoint (IP or hostname): " -e -i "$default_endpoint" ENDPOINT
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
	systemctl disable --now "wg-quick@${WG_IFACE}" 2>/dev/null || true
	rm -rf /etc/wireguard
	apt remove --purge -y wireguard >/dev/null 2>&1 || true
	echo "WireGuard configuration removed."
	exit 0
}

function manage_menu() {
	echo "WireGuard appears to be already installed (found $WG_CONF)."
	echo "What do you want to do?"
	echo "  1) Add a new client"
	echo "  2) Remove WireGuard"
	echo "  3) Exit"
	local MENU_OPTION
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
