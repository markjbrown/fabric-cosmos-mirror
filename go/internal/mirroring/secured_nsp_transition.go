package mirroring

func SecuredTransitionMain(args []string) error {
	return workspaceIdentityMain(args, "secured-nsp-transition", &nspNetwork{mode: "Learning", fabricAccess: "SecuredByPerimeter"})
}
