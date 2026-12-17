package mirroring

func PrivateFirewallMain(args []string) error {
	return workspaceIdentityMain(args, "private-endpoint-firewall-workspace-identity", &firewallNetwork{})
}
