"""Prepared Private Endpoint + NSP Transition + Workspace Identity."""
from network import NspNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(NspNetwork("Learning", private_endpoint=True), __doc__)
