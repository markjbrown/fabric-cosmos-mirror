"""Private Endpoint + temporary firewall setup + Workspace Identity."""
from network import FirewallNetwork
from workspace_identity import main

if __name__ == "__main__":
    main(FirewallNetwork(), __doc__)
