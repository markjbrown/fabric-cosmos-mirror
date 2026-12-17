package mirroring

func SecuredNoAssociationMain(args []string) error {
	return workspaceIdentityMain(args, "secured-no-association", &securedNetwork{})
}
