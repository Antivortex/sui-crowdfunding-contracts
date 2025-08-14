module funding_addr::convo_token {
    use sui::coin::{Self, Coin, TreasuryCap, CoinMetadata};

    use funding_addr::funding_roles::{Self, RolesState};

    // --- Constants ---

    /// Using 3 decimals
    const CONVO_DECIMALS: u8 = 3;
    const CONVO_TOTAL_SUPPLY: u64 = 1_000_000_000_000; // 1 billion with 3 decimals

    #[error]
    const E_NOT_MINTER: u64 = 101;
    #[error]
    const E_MINT_CAP_REACHED: u64 = 102;
    #[error]
    const E_NOT_OWNER: u64 = 103;

    // --- Structs ---

    /// The CONVO token one-time witness
    public struct CONVO has drop {}

    /// Capability object granting admin access to this module's RolesState.
    /// Separate from the RolesState owner for potential delegation.
    public struct TokenAdminCap has key, store {
        id: UID
    }

    /// Module state holding the TreasuryCap and RolesState.
    public struct TokenModuleState has key, store {
        id: UID,
        treasury_cap: TreasuryCap<CONVO>,
        roles: RolesState
    }

    public fun total_supply(): u64 { CONVO_TOTAL_SUPPLY }

    // --- Init --- 

    fun init(ctx: &mut TxContext) {
        let sender = tx_context::sender(ctx);

        // Create Treasury Cap
        let (treasury_cap, metadata) = coin::create_currency<CONVO>(
            CONVO {}, // One-Time-Witness
            CONVO_DECIMALS,
            b"CONVO",
            b"Convostake Token",
            b"Token for Convostake platform governance and utility",
            option::none(), // No icon URL for now
            ctx
        );

        // Create Roles State for this module
        let mut module_roles = funding_roles::create_roles_state(ctx);
        // Grant deployer MINTER role initially
        funding_roles::add_role_member(&mut module_roles, sender, funding_roles::minter_role(), ctx);
        // Deployer is already owner by default in create_roles_state

        // Create admin capability for the deployer
        let admin_cap = TokenAdminCap {
            id: object::new(ctx)
        };

        // Create and share the module state
        let state = TokenModuleState {
            id: object::new(ctx),
            treasury_cap,
            roles: module_roles
        };

        // Transfer initial objects
        transfer::public_transfer(metadata, sender);
        transfer::public_transfer(admin_cap, sender);
        // Share the main state object so others can interact (e.g., get roles reference)
        transfer::share_object(state);
    }

    // --- Entry Functions ---

    /// Mints new CONVO tokens. Only callable by an address with the MINTER role.
    public entry fun mint(
        state: &mut TokenModuleState, 
        amount: u64, 
        recipient: address, 
        ctx: &mut TxContext
    ) {
        assert!(funding_roles::is_minter(&state.roles, tx_context::sender(ctx)), E_NOT_MINTER);
        
        let total_supply = coin::total_supply(&state.treasury_cap);
        assert!(total_supply + amount <= CONVO_TOTAL_SUPPLY, E_MINT_CAP_REACHED);

        let new_coin = coin::mint(&mut state.treasury_cap, amount, ctx);
        transfer::public_transfer(new_coin, recipient);
    }

    /// Burns CONVO tokens owned by the sender. Only callable by an address with the MINTER role.
    public entry fun burn(
        state: &mut TokenModuleState, 
        coin_to_burn: Coin<CONVO>, 
        ctx: &mut TxContext
    ) {
        let sender = tx_context::sender(ctx);
        assert!(funding_roles::is_minter(&state.roles, sender), E_NOT_MINTER);
        
        // While only minter can call, ensure the coin *is* owned by the sender calling burn
        // This is implicitly checked by the framework as coin_to_burn is an owned object argument

        coin::burn(&mut state.treasury_cap, coin_to_burn);
    }

    // --- Role Management Functions (via AdminCap) ---

    /// Allows the TokenAdminCap holder (initially deployer) to add an admin to the token module's RolesState.
    public entry fun add_token_admin(
        state: &mut TokenModuleState,
        cap: TokenAdminCap, // Pass cap by value for ownership check
        admin_addr: address,
        ctx: &mut TxContext
    ) {
        // Use the owner function from the roles module, requires mutable access to roles
        funding_roles::add_admin(&mut state.roles, admin_addr, ctx);
        // Return the capability to the sender
        transfer::public_transfer(cap, tx_context::sender(ctx));
    }

    /// Allows the TokenAdminCap holder to remove an admin.
    public entry fun remove_token_admin(
        state: &mut TokenModuleState,
        cap: TokenAdminCap, // Pass cap by value for ownership check
        admin_addr: address,
        ctx: &mut TxContext
    ) {
        funding_roles::remove_admin(&mut state.roles, admin_addr, ctx);
        // Return the capability to the sender
        transfer::public_transfer(cap, tx_context::sender(ctx));
    }

    /// Allows a token admin (or owner) to add a minter.
    public entry fun add_minter(
        state: &mut TokenModuleState, 
        minter_addr: address, 
        ctx: &mut TxContext
    ) {
        // Use the admin function from the roles module
        funding_roles::add_role_member(&mut state.roles, minter_addr, funding_roles::minter_role(), ctx);
    }

    /// Allows a token admin (or owner) to remove a minter.
    public entry fun remove_minter(
        state: &mut TokenModuleState, 
        minter_addr: address, 
        ctx: &mut TxContext
    ) {
        funding_roles::remove_role_member(&mut state.roles, minter_addr, funding_roles::minter_role(), ctx);
    }

    public entry fun transfer_ownership(
        state: &mut TokenModuleState,
        metadata: CoinMetadata<CONVO>,
        admin_cap: TokenAdminCap,
        new_owner: address,
        ctx: &mut TxContext
    ) {
        let sender = ctx.sender();
        assert!(funding_roles::is_owner(&state.roles, sender), E_NOT_OWNER);

        // Grant MINTER role FIRST (while sender is still owner)
        funding_roles::add_role_member(&mut state.roles, new_owner, funding_roles::minter_role(), ctx);

        // Remove MINTER role from the old owner (sender) BEFORE transferring ownership
        // Check if sender even has the role first to avoid unnecessary abort
        if (funding_roles::is_minter(&state.roles, sender)) {
            funding_roles::remove_role_member(&mut state.roles, sender, funding_roles::minter_role(), ctx);
        };

        // THEN, transfer ownership within the RolesState
        funding_roles::transfer_ownership(&mut state.roles, new_owner, ctx);

        // Finally, transfer the capability objects
        transfer::public_transfer(metadata, new_owner);
        transfer::public_transfer(admin_cap, new_owner);
    }

    // --- View Functions ---

    /// Public view function to check if an address is a minter in this module.
    public fun is_minter(state: &TokenModuleState, addr: address): bool {
        funding_roles::is_minter(&state.roles, addr)
    }

     /// Public view function to check if an address is an admin in this module.
    public fun is_admin(state: &TokenModuleState, addr: address): bool {
        funding_roles::is_admin(&state.roles, addr)
    }

    /// Public view function to check if an address is the owner in this module.
    public fun is_owner(state: &TokenModuleState, addr: address): bool {
        funding_roles::is_owner(&state.roles, addr)
    }

} 