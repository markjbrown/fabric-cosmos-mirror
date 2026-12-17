package mirroring

func PrivateTransitionMain(args []string) error {
	return workspaceIdentityMain(args, "private-nsp-transition", &nspNetwork{mode: "Learning", privateEndpoint: true})
}
