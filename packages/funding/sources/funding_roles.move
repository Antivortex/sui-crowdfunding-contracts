module funding_addr::funding_roles {
    use sui::table::{Self, Table};
    use sui::event;

    // --- Constants ---

    #[error]
    const E_NOT_OWNER: u64 = 1;
    #[error]
    const E_NOT_ADMIN: u64 = 2;
    #[error]
    const E_ALREADY_ADMIN: u64 = 3;
    #[error]
    const E_CANNOT_REMOVE_OWNER_ADMIN: u64 = 4;
    #[error]
    const E_ROLE_ALREADY_ASSIGNED: u64 = 5;
    #[error]
    const E_ROLE_NOT_ASSIGNED: u64 = 6;
    #[error]
    const E_INVALID_ROLE: u64 = 7;
    #[error]
    const E_INVALID_ADDRESS: u64 = 8;

    // --- Role Bitmasks ---

    const ROLE_NONE: u8 = 0;
    const ROLE_ADMIN: u8 = 1; // 0000 0001
    const ROLE_MINTER: u8 = 2; // 0000 0010
    const ROLE_FUNDING_CREATOR: u8 = 4; // 0000 0100
    const ROLE_FUNDING_FACILITATOR: u8 = 8; // 0000 1000
    const ROLE_CONTENT_EVALUATOR: u8 = 16; // 0001 0000
    // Owner is implicit via the owner field in RolesState

    // --- Events ---

    /// Emitted when a role is assigned to an address.
    public struct RoleAdded has copy, drop {
        admin_or_owner: address,
        member: address,
        role_added: u8
    }

    /// Emitted when a role is removed from an address.
    public struct RoleRemoved has copy, drop {
        admin_or_owner: address,
        member: address,
        role_removed: u8
    }

    /// Emitted when ownership of the RolesState is transferred.
    public struct OwnershipTransferred has copy, drop {
        old_owner: address,
        new_owner: address
    }

    // --- Public Role Accessors ---
    
    /// Returns the admin role value
    public fun admin_role(): u8 { ROLE_ADMIN }
    
    /// Returns the minter role value
    public fun minter_role(): u8 { ROLE_MINTER }
    
    /// Returns the funding creator role value
    public fun funding_creator_role(): u8 { ROLE_FUNDING_CREATOR }
    
    /// Returns the funding facilitator role value
    public fun funding_facilitator_role(): u8 { ROLE_FUNDING_FACILITATOR }
    
    /// Returns the content evaluator role value
    public fun content_evaluator_role(): u8 { ROLE_CONTENT_EVALUATOR }

    // --- Objects ---

    /// State object holding the roles table and owner address.
    /// Each module (token, staking, funding) will own an instance of this.
    public struct RolesState has key, store {
        id: UID,
        owner: address,
        /// Table mapping address to a bitmask of roles (u8).
        roles: Table<address, u8>,
        /// Keep track of addresses for role count iteration (simplified)
        role_members: vector<address> // Note: May hit gas limits for large numbers
    }

    // --- Public Functions ---

    /// Creates a new RolesState object. The sender becomes the owner.
    public fun create_roles_state(ctx: &mut TxContext): RolesState {
        let sender = tx_context::sender(ctx);
        RolesState {
            id: object::new(ctx),
            owner: sender,
            roles: table::new<address, u8>(ctx),
            role_members: vector::empty<address>()
        }
    }

    // --- Owner Functions ---

    /// Allows the owner to add an admin.
    public entry fun add_admin(state: &mut RolesState, admin_addr: address, ctx: &mut TxContext) {
        assert!(tx_context::sender(ctx) == state.owner, E_NOT_OWNER);
        
        let sender = tx_context::sender(ctx);
        
        // Check if the address already has roles
        if (table::contains<address, u8>(&state.roles, admin_addr)) {
            let roles = table::borrow_mut<address, u8>(&mut state.roles, admin_addr);
            assert!((*roles & ROLE_ADMIN) == 0, E_ALREADY_ADMIN);
            *roles = *roles | ROLE_ADMIN;
        } else {
            table::add(&mut state.roles, admin_addr, ROLE_ADMIN);
            table::borrow_mut<address, u8>(&mut state.roles, admin_addr);
        };
        
        if (!vector::contains(&state.role_members, &admin_addr)) {
             vector::push_back(&mut state.role_members, admin_addr);
        };
        
        event::emit(RoleAdded {
            admin_or_owner: sender,
            member: admin_addr,
            role_added: ROLE_ADMIN
        });
    }

    /// Allows the owner to remove an admin.
    public entry fun remove_admin(state: &mut RolesState, admin_addr: address, ctx: &mut TxContext) {
        assert!(tx_context::sender(ctx) == state.owner, E_NOT_OWNER);
        let sender = tx_context::sender(ctx);
        // Owner cannot remove themselves as admin implicitly
        assert!(admin_addr != state.owner, E_CANNOT_REMOVE_OWNER_ADMIN);

        let current_roles = table::borrow_mut(&mut state.roles, admin_addr);
        assert!((*current_roles & ROLE_ADMIN) != 0, E_ROLE_NOT_ASSIGNED);
        
        event::emit(RoleRemoved {
            admin_or_owner: sender,
            member: admin_addr,
            role_removed: ROLE_ADMIN
        });
        
        *current_roles = *current_roles & (0xFF ^ ROLE_ADMIN);

        if(*current_roles == ROLE_NONE) {
            table::remove(&mut state.roles, admin_addr);
        }
    }

    /// Allows the owner to transfer ownership to a new address.
    public entry fun transfer_ownership(state: &mut RolesState, new_owner: address, ctx: &mut TxContext) {
        let sender = tx_context::sender(ctx);
        assert!(is_owner(state, sender), E_NOT_OWNER);
        
        let old_owner = state.owner;
        assert!(new_owner != @0x0, E_INVALID_ADDRESS); 

        if (!table::contains(&state.roles,new_owner)) { 
            table::add(&mut state.roles,new_owner, ROLE_NONE); 
            };

        // Transfer ownership
        state.owner = new_owner;
        
        event::emit(OwnershipTransferred {
            old_owner: old_owner,
            new_owner: new_owner
        });
        
        let current_roles = table::borrow_mut<address, u8>(&mut state.roles, new_owner);
        if ((*current_roles & ROLE_ADMIN) == 0) {
            *current_roles = *current_roles | ROLE_ADMIN;
        }
    }

    // --- Admin Functions ---

    /// Allows an admin (or owner) to add a role member.
    public entry fun add_role_member(state: &mut RolesState, member_addr: address, role_to_add: u8, ctx: &mut TxContext) {
        let sender = tx_context::sender(ctx);
        assert!(is_admin(state, sender) || is_owner(state, sender), E_NOT_ADMIN);
        assert!(is_valid_role(role_to_add) && role_to_add != ROLE_ADMIN, E_INVALID_ROLE); // Admins manage other roles, not other admins

        // Check if the address already has roles
        if (table::contains<address, u8>(&state.roles, member_addr)) {
            let roles = table::borrow_mut<address, u8>(&mut state.roles, member_addr);
            assert!((*roles & role_to_add) == 0, E_ROLE_ALREADY_ASSIGNED);
            *roles = *roles | role_to_add;
        } else {
            // Add a new entry with ROLE_NONE
            table::add(&mut state.roles, member_addr, role_to_add);
        };

        if (!vector::contains(&state.role_members, &member_addr)) {
            vector::push_back(&mut state.role_members, member_addr);
        };
        
        event::emit(RoleAdded {
            admin_or_owner: sender,
            member: member_addr,
            role_added: role_to_add
        });
    }

    /// Allows an admin (or owner) to remove a role member.
    public entry fun remove_role_member(state: &mut RolesState, member_addr: address, role_to_remove: u8, ctx: &mut TxContext) {
        let sender = tx_context::sender(ctx);
        assert!(is_admin(state, sender) || is_owner(state, sender), E_NOT_ADMIN);
        assert!(is_valid_role(role_to_remove) && role_to_remove != ROLE_ADMIN, E_INVALID_ROLE); // Admins manage other roles
        assert!(member_addr != state.owner, E_CANNOT_REMOVE_OWNER_ADMIN); // Cannot remove roles from owner

        let current_roles = table::borrow_mut(&mut state.roles, member_addr);
        assert!((*current_roles & role_to_remove) != 0, E_ROLE_NOT_ASSIGNED);
        
        event::emit(RoleRemoved {
            admin_or_owner: sender,
            member: member_addr,
            role_removed: role_to_remove
        });
        
        *current_roles = *current_roles & (0xFF ^ role_to_remove);

        if(*current_roles == ROLE_NONE) {
            table::remove(&mut state.roles, member_addr);
            let (found, index) = vector::index_of<address>(&state.role_members, &member_addr);
            if (found) {
                vector::remove(&mut state.role_members, index);
            };
        }
    }

    public entry fun remove_all_roles(state: &mut RolesState, member_addr: address, ctx: &mut TxContext) {
        let sender = ctx.sender();
        assert!(is_admin(state, sender) || is_owner(state, sender), E_NOT_ADMIN);
        assert!(member_addr != state.owner, E_CANNOT_REMOVE_OWNER_ADMIN);

        table::remove(&mut state.roles, member_addr);
        let (found, index) = vector::index_of<address>(&state.role_members, &member_addr);
        if (found) {
            vector::remove(&mut state.role_members, index);
        };

    }

    // --- View Functions ---

    /// Checks if an address has a specific role.
    public fun has_role(state: &RolesState, addr: address, role: u8): bool {
        assert!(is_valid_role(role), E_INVALID_ROLE);
        if (table::contains<address, u8>(&state.roles, addr)) {
            let current_roles = table::borrow(&state.roles, addr);
            (*current_roles & role) != 0
        } else {
            false
        }
    }

    /// Checks if an address is the owner.
    public fun is_owner(state: &RolesState, addr: address): bool {
        state.owner == addr
    }

    /// Checks if an address is an admin.
    public fun is_admin(state: &RolesState, addr: address): bool {
        // Owner is implicitly an admin for managing roles
        if (is_owner(state, addr)) { return true };
        has_role(state, addr, ROLE_ADMIN)
    }

     /// Checks if an address is a minter.
    public fun is_minter(state: &RolesState, addr: address): bool {
        has_role(state, addr, ROLE_MINTER)
    }

     /// Checks if an address is a funding creator.
    public fun is_funding_creator(state: &RolesState, addr: address): bool {
        has_role(state, addr, ROLE_FUNDING_CREATOR)
    }

     /// Checks if an address is a funding facilitator.
    public fun is_funding_facilitator(state: &RolesState, addr: address): bool {
        has_role(state, addr, ROLE_FUNDING_FACILITATOR)
    }

     /// Checks if an address is a content evaluator.
    public fun is_content_evaluator(state: &RolesState, addr: address): bool {
        has_role(state, addr, ROLE_CONTENT_EVALUATOR)
    }

    /// Counts the number of addresses with a specific role.
    /// WARNING: This iterates over all members and can be gas-intensive.
    public fun count_role_members(state: &RolesState, role: u8): u64 {
        assert!(is_valid_role(role), E_INVALID_ROLE);
        let mut count = 0u64;
        let mut i = 0u64;
        let len = vector::length(&state.role_members);
        while (i < len) {
            let member_addr = *vector::borrow(&state.role_members, i);
            if (has_role(state, member_addr, role)) {
                count = count + 1;
            };
            i = i + 1;
        };
        // Also check the owner if the role is ADMIN
        if (role == ROLE_ADMIN && !table::contains<address, u8>(&state.roles, state.owner)) {
             // Owner is implicitly admin, count them if not explicitly in table
             // Simplified: Assuming owner isn't added to role_members unless explicitly given another role
             count = count + 1; // Add owner if checking for admins
        };

        count
    }


    // --- Internal Functions ---

    /// Checks if a given u8 corresponds to a single valid role (excluding ROLE_NONE).
    fun is_valid_role(role: u8): bool {
        role == ROLE_ADMIN ||
        role == ROLE_MINTER ||
        role == ROLE_FUNDING_CREATOR ||
        role == ROLE_FUNDING_FACILITATOR ||
        role == ROLE_CONTENT_EVALUATOR
    }

    // --- Test Functions ---
    // Add tests here later
} 