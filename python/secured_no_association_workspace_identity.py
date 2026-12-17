"""Prepared SecuredByPerimeter + Private Endpoint + no association + Workspace Identity."""
from network import SecuredNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(SecuredNetwork(), __doc__)
