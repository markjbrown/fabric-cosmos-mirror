package mirroring

func PrivateEnforcedMain(args []string) error {
	return workspaceIdentityMain(args, "private-nsp-enforced", &nspNetwork{mode: "Enforced", fabricAccess: "Disabled"})
}
