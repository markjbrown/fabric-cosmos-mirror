package mirroring

func PublicMain(args []string) error {
	return workspaceIdentityMain(args, "public-workspace-identity", nil)
}
