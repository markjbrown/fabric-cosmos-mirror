package mirroring

func SecuredEnforcedMain(args []string) error {
	return workspaceIdentityMain(args, "secured-nsp-enforced", &nspNetwork{mode: "Enforced", fabricAccess: "SecuredByPerimeter"})
}
