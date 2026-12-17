"""Prepared Selected networks + NSP Transition + Workspace Identity."""
from network import NspNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(NspNetwork("Learning", selected=True), __doc__)
