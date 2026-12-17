package mirroring

func NspEnforcedMain(args []string) error {
	return workspaceIdentityMain(args, "nsp-enforced-workspace-identity", &nspNetwork{mode: "Enforced"})
}
