"""Prepared SecuredByPerimeter + NSP Transition with Fabric service tags + Workspace Identity."""
from network import NspNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(NspNetwork("Learning", fabric_access="SecuredByPerimeter"), __doc__)
