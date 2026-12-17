"""Prepared Selected networks + NSP Enforced + Workspace Identity."""
from network import NspNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(NspNetwork("Enforced", selected=True), __doc__)
