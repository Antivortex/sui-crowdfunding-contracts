module funding_addr::convo_staking {
    use sui::coin::{Self, Coin};
    use sui::balance::{Self, Balance};
    use sui::clock::{Clock};
    use sui::table::{Self, Table};

    // Import USDC from Circle's package
    use usdc::usdc::USDC;

    use funding_addr::funding_roles::{Self, RolesState};
    use funding_addr::convo_token::{Self, CONVO};

    // --- Constants ---

    #[error]
    const E_NOT_ADMIN: u64 = 201;
    #[error]
    const E_STAKE_TOO_SMALL: u64 = 202;
    #[error]
    const E_INSUFFICIENT_STAKE_TO_UNSTAKE: u64 = 203;
    #[error]
    const E_NO_STAKE_FOUND: u64 = 204;
    #[error]
    const E_NO_PENDING_REWARDS: u64 = 205;
    #[error]
    const E_TRANSFER_FAILED: u64 = 206;
    #[error]
    const E_MIN_STAKE_TOO_HIGH: u64 = 207;
    #[error]
    const E_DEPOSIT_TOO_SMALL: u64 = 208;
    #[error]
    const E_NO_STAKE_TO_RECEIVE_REVENUE: u64 = 209;
    #[error]
    const E_NOT_OWNER: u64 = 210;

    const U64_MAX: u64 = 18_446_744_073_709_551_615;
    const MIN_STAKE_TOTAL_SUPPLY_DIVISOR: u64 = 1_000_000;

    const REWARD_PRECISION_FACTOR: u128 = 1_000_000_000_000;

    // --- Structs ---

    /// Information about a single stake.
    public struct StakeInfo has store {
        owner: address,
        amount: u64,
        user_reward_per_token_paid: u128,
        rewards: u128
    }

    public struct StakeDto has copy {
        owner: address,
        amount: u64,
        user_reward_per_token_paid: u128,
        rewards: u128
    }

    /// Shared object containing the staking pool state.
    public struct StakingModuleState has key, store {
        id: UID,
        roles: RolesState,
        convo_balance: Balance<CONVO>,
        usdc_balance: Balance<USDC>,
        // Minimum amount required for staking
        min_stake_amount: u64,
        /// Stores StakeInfo keyed by staker address.
        stakes: Table<address, StakeInfo>,
        /// Tracks the cumulative rewards earned per smallest unit of staked CONVO. Scaled by REWARD_PRECISION_FACTOR.
        reward_per_token_stored: u128,
        /// Minimum deposit amount required for the deposit function.
        min_deposit_amount: u64,
        /// If Some, deposits are directly transferred to this address, bypassing staking.
        single_owner_address: Option<address>
    }

    // --- Init ---

    fun init(ctx: &mut TxContext) {
        let sender = ctx.sender();

        // Create Roles State for this module
        let mut module_roles = funding_roles::create_roles_state(ctx);
        // Grant deployer ADMIN role initially
        module_roles.add_role_member(sender, funding_roles::admin_role(), ctx);
        // Deployer is already owner by default

        // Create and share the module state object
        let state = StakingModuleState {
            id: object::new(ctx),
            roles: module_roles,
            min_stake_amount: convo_token::total_supply() / MIN_STAKE_TOTAL_SUPPLY_DIVISOR, // Default: 1 CONVO token, 1000 min CONVO units
            convo_balance: balance::zero<CONVO>(),
            usdc_balance: balance::zero<USDC>(),
            stakes: table::new<address, StakeInfo>(ctx),
            // Initialize reward tracking fields
            reward_per_token_stored: 0u128,
            min_deposit_amount: 1_000_000, // Default min deposit 1 USDC (6 decimals)
            single_owner_address: option::none(),
        };

        transfer::share_object(state);
    }

    // --- Admin Functions ---

    /// Set the minimum amount required for staking.
    public entry fun set_min_stake_amount(
        info: &mut StakingModuleState,
        new_amount: u64,
        ctx: &mut TxContext
    ) {
        assert!(funding_roles::is_admin(&info.roles, tx_context::sender(ctx)), E_NOT_ADMIN);
        assert!(new_amount <= convo_token::total_supply(), E_MIN_STAKE_TOO_HIGH);
        info.min_stake_amount = new_amount;
    }

    /// Set the minimum deposit amount required for the deposit function.
    public entry fun set_min_deposit_amount(
        state: &mut StakingModuleState,
        new_amount: u64,
        ctx: &mut TxContext
    ) {
        assert!(funding_roles::is_admin(&state.roles, tx_context::sender(ctx)), E_NOT_ADMIN);
        // Add a basic sanity check if desired, e.g., assert!(new_amount > 0, ...);
        state.min_deposit_amount = new_amount;
    }

    /// Set the single owner address for direct deposit transfers.
    public entry fun set_single_owner_address(
        state: &mut StakingModuleState,
        new_owner: address,
        ctx: &mut TxContext
    ) {
        assert!(funding_roles::is_owner(&state.roles, tx_context::sender(ctx)), E_NOT_OWNER);
        state.single_owner_address = option::some(new_owner);
    }

    /// Remove the single owner address configuration, reverting to staking logic for deposits.
    public entry fun remove_single_owner_address(
        state: &mut StakingModuleState,
        ctx: &mut TxContext
    ) {
        assert!(funding_roles::is_owner(&state.roles, tx_context::sender(ctx)), E_NOT_OWNER);
        state.single_owner_address = option::none();
    }

    // --- Staking Functions ---

    /// Stake CONVO tokens.
    public entry fun stake(
        info: &mut StakingModuleState, 
        stake_coin: Coin<CONVO>, 
        ctx: &mut TxContext
    ) {
        let sender = ctx.sender();
        let amount = stake_coin.value();
        assert!(amount >= info.min_stake_amount, E_STAKE_TOO_SMALL);

        // --- Update rewards before modifying stake ---
        update_reward(info, sender);

        if (table::contains(&info.stakes, sender)) {
            let stake_info = table::borrow_mut(&mut info.stakes, sender);
            stake_info.amount = stake_info.amount + amount;
        } else {
            let stake_info = StakeInfo {
                owner: sender,
                amount: amount,
                user_reward_per_token_paid: info.reward_per_token_stored,
                rewards: (0 as u128)
            };
            table::add(&mut info.stakes, sender, stake_info);
        };

        // Add the staked coin to the module's balance
        info.convo_balance.join(stake_coin.into_balance());
    }

    /// Unstake CONVO tokens.
    public entry fun unstake(
        state: &mut StakingModuleState, 
        amount: u64, 
        ctx: &mut TxContext
    ) {
        let sender = ctx.sender();
        assert!(table::contains(&state.stakes, sender), E_NO_STAKE_FOUND);

        update_reward(state, sender);

        let stake_info = table::borrow_mut(&mut state.stakes, sender);
        assert!(stake_info.amount >= amount, E_INSUFFICIENT_STAKE_TO_UNSTAKE);
        
        stake_info.amount = stake_info.amount - amount;

        // Remove stake info and staker address if amount becomes zero
        let stake_amount_after = stake_info.amount;
        if (stake_amount_after == 0) {
            let removed_stake_info = table::remove(&mut state.stakes, sender);
            // Destruct the stake_info since it does not have drop ability
            let StakeInfo { owner: _, amount: _, user_reward_per_token_paid: _, rewards: _ } = removed_stake_info;
        };

        // Transfer CONVO back to the sender
        let split_balance = state.convo_balance.split(amount);
        let convo_coin = coin::from_balance(split_balance, ctx);
        transfer::public_transfer(convo_coin, sender);
    }

    // --- Revenue Functions ---

    /// Internal logic for adding USDC revenue to the staking pool.
    public fun deposit(
        state: &mut StakingModuleState,
        deposit_coin: Coin<USDC>,
        _ctx: &mut TxContext // Context not needed here, but help for entry signature consistency
    ) {
        let deposit_amount = deposit_coin.value();

        // Check if direct transfer mode is enabled
        if (option::is_some(&state.single_owner_address)) {
            // Direct transfer mode: send coin to single owner
            let owner_addr = *option::borrow(&state.single_owner_address);
            transfer::public_transfer(deposit_coin, owner_addr);
            // Exit early, do not process as staking revenue
            return
        };

        // --- Staking Revenue Mode (single_owner_address is None) ---

        // Check minimum deposit against configurable amount
        assert!(deposit_amount >= state.min_deposit_amount, E_DEPOSIT_TOO_SMALL);

        // NEW CHECK: Ensure there is stake before accepting revenue
        let total_staked = state.convo_balance.value();
        assert!(total_staked > 0, E_NO_STAKE_TO_RECEIVE_REVENUE);

        // Add the new revenue to the pool
        state.usdc_balance.join(deposit_coin.into_balance());

        // --- Update global reward rate *again* to account for the revenue just added ---
        // Pass revenue_amount here, which is >= 1_000_000
        update_reward_rate(state, deposit_amount);
    }

    /// Entry point to add USDC revenue to the staking pool.
    public entry fun external_deposit(
        state: &mut StakingModuleState,
        deposit_coin: Coin<USDC>,
        ctx: &mut TxContext 
    ) {
        deposit(state, deposit_coin, ctx);
    }

    /// Allows a staker to claim their accumulated USDC rewards.
    public entry fun claim_reward(
        state: &mut StakingModuleState,
        ctx: &mut TxContext
    ) {
        let sender = ctx.sender();
        assert!(table::contains(&state.stakes, sender), E_NO_STAKE_FOUND);

        // --- Update rewards (calculates earned rewards and stores them in stake_info.rewards) ---
        update_reward(state, sender);

        let stake_info = table::borrow_mut(&mut state.stakes, sender);

        let reward_amount = stake_info.rewards;
        assert!(reward_amount > 0u128, E_NO_PENDING_REWARDS);

        // Safely convert potential reward amount (u128) to u64, capping if necessary
        let payout_capped_u64 = if (reward_amount > (U64_MAX as u128)) {
            U64_MAX
        } else {
            (reward_amount as u64)
        };

        stake_info.rewards = 0u128;

        // Get available balance *after* updating user rewards
        let available_usdc = state.usdc_balance.value();
        
        // Determine final payout, capped by available balance
        let final_payout = if (payout_capped_u64 > available_usdc) {
            available_usdc
        } else {
            payout_capped_u64
        };

        if (final_payout > 0) {
            // !!! Critical: Add check for available balance before splitting !!!
            let split_balance = state.usdc_balance.split(final_payout);
            let reward_coin = coin::from_balance(split_balance, ctx);
            transfer::public_transfer(reward_coin, sender);
        } else {
            // This case should ideally not be reached if reward_amount > 0 check passed
            // but can happen if available_usdc is somehow less than rewards.
             abort E_TRANSFER_FAILED
        }
    }

    // --- Internal Reward Calculation Functions ---

    /// Updates reward calculations for a specific user based on global state changes.
    /// Should be called BEFORE any action that modifies the user's stake amount or the global reward rate.
    fun update_reward(state: &mut StakingModuleState, user: address) {

        if (!table::contains(&state.stakes, user)) {
            // User has no stake, nothing to update for them
            return
        };

        // Get mutable borrow *once*
        let stake_info = table::borrow_mut(&mut state.stakes, user);

        let reward_per_token_stored = state.reward_per_token_stored;
        let user_reward_per_token_paid = stake_info.user_reward_per_token_paid;
        let stake_amount = stake_info.amount;
        let mut earned_amount = 0u128;

        // Only calculate if global rate hasn't decreased (shouldn't happen)
        if (reward_per_token_stored >= user_reward_per_token_paid) {
             // Calculate rewards: (stake * (global_rate - user_last_rate)) / precision
            let rate_difference = reward_per_token_stored - user_reward_per_token_paid;
            earned_amount = ((stake_amount as u128) * rate_difference) / REWARD_PRECISION_FACTOR;
        };
        // If rate decreased, earned_amount remains 0
        // --- End of inlined logic --- 
        
        // Add earned rewards to pending rewards (both are u128)
        stake_info.rewards = stake_info.rewards + earned_amount;
        // Record the reward rate at which these rewards were calculated/updated
        stake_info.user_reward_per_token_paid = state.reward_per_token_stored;
    }

    /// Updates only the global reward rate based on time passed and revenue added.
    /// `revenue_just_added` is the amount of revenue added *in the current transaction step*,
    /// used to update the rate accurately *after* the balance reflects the addition.
    fun update_reward_rate(state: &mut StakingModuleState, revenue_just_added: u64) {
        let total_staked = state.convo_balance.value();

        // Don't update if o stake exists
        if (total_staked > 0) {

            // Calculate the increase in reward per token based on revenue added since last update.
            // Increase = (revenue_added * precision) / total_staked
            let reward_increase =
                if (revenue_just_added > 0) {
                    ((revenue_just_added as u128) * REWARD_PRECISION_FACTOR) / (total_staked as u128)
                } else {
                    0u128
                };

            state.reward_per_token_stored = state.reward_per_token_stored + reward_increase;
        }
    }

    // --- View Functions ---

    public fun min_stake_amount(info: &StakingModuleState): u64 {
        info.min_stake_amount
    }

    public fun total_staked_convo(info: &StakingModuleState): u64 {
        balance::value(&info.convo_balance)
    }

    public fun total_revenue_usdc(info: &StakingModuleState): u64 {
        balance::value(&info.usdc_balance)
    }

    /// Returns a copy of the stake information for a given address.
    public fun get_stake_info(state: &StakingModuleState, addr: address): option::Option<StakeDto> {
        if (table::contains(&state.stakes, addr)) {
            let stake_ref = table::borrow(&state.stakes, addr);
            // Create DTO from reference
            option::some<StakeDto>(StakeDto {
                 owner: stake_ref.owner,
                 amount: stake_ref.amount,
                 user_reward_per_token_paid: stake_ref.user_reward_per_token_paid,
                 rewards: stake_ref.rewards
            })
        } else {
            option::none<StakeDto>()
        }
    }

    /// Calculates the currently claimable rewards for a user without modifying state.
    /// Note: This performs calculation; may differ slightly from stored `rewards` if state changed since last user update.
    public fun view_pending_rewards(state: &StakingModuleState, user: address, _clock: &Clock): u128 {
        if (!table::contains(&state.stakes, user)) {
            return 0u128
        };

        let stake_info = table::borrow(&state.stakes, user);

        // Recalculate earned based on current stored rate.
        let current_global_rate = state.reward_per_token_stored;
        let user_last_recorded_rate = stake_info.user_reward_per_token_paid;
        let stake_amount = (stake_info.amount as u128);

        if (current_global_rate < user_last_recorded_rate) { return stake_info.rewards };

        let rate_difference = current_global_rate - user_last_recorded_rate;
        let newly_earned = (stake_amount * rate_difference) / REWARD_PRECISION_FACTOR;

        return stake_info.rewards + newly_earned
    }
    
    /// Public view function to check if an address is an admin in this module.
    public fun is_admin(info: &StakingModuleState, addr: address): bool {
        funding_roles::is_admin(&info.roles, addr)
    }

    /// Public view function to check if an address is the owner in this module.
    public fun is_owner(info: &StakingModuleState, addr: address): bool {
        funding_roles::is_owner(&info.roles, addr)
    }

} 