"""Prepared Private Endpoint + NSP Enforced with Fabric service tags + Workspace Identity."""
from network import NspNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(NspNetwork("Enforced", fabric_access="Disabled"), __doc__)
