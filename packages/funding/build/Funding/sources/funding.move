module funding_addr::funding {
    use sui::coin::{Self, Coin};
    use sui::balance::{Self, Balance};
    use sui::clock::{Self, Clock};
    use sui::vec_set::{Self, VecSet};
    use sui::table::{Self, Table};
    
    use usdc::usdc::USDC;
    
    use funding_addr::funding_roles::{Self};
    use funding_addr::funding_admin::{Self, FundingAdminState};
    use funding_addr::convo_staking::{Self, StakingModuleState};
    
    const BASIS_POINTS_MAX: u64 = 10000; // For percentage calculations (e.g., 1% = 100)
    
    #[error] const E_NOT_FUNDING_CREATOR: u64 = 301;
    #[error] const E_NOT_FUNDING_FACILITATOR: u64 = 302;
    #[error] const E_NOT_CONTENT_EVALUATOR: u64 = 303;
    #[error] const E_PARTICIPANT_NOT_FOUND: u64 = 307;
    #[error] const E_ALREADY_ACCEPTED: u64 = 308;
    #[error] const E_WRONG_FUNDING_PHASE: u64 = 309;
    #[error] const E_DEADLINE_REACHED: u64 = 311;
    #[error] const E_ALREADY_VOTED: u64 = 312;
    #[error] const E_INVALID_PARTICIPANT_MULTIPLIER: u64 = 313;
    #[error] const E_EMPTY_PARTICIPANTS_LIST: u64 = 314;
    #[error] const E_FUNDING_NOT_SPONSORABLE: u64 = 315;
    #[error] const E_INVALID_FUNDING_TYPE: u64 = 317;
    #[error] const E_INVALID_CONVERSATION_ROLE: u64 = 318;
    #[error] const E_INVALID_BET_AMOUNT: u64 = 321;
    #[error] const E_EVALUATION_BET_ALREADY_PLACED: u64 = 322;
    #[error] const E_DISPUTING_BET_ALREADY_PLACED: u64 = 323;
    #[error] const E_NO_EVALUATION_BET_TO_DISPUTE: u64 = 324;
    #[error] const E_DISPUTING_BET_WRONG_AMOUNT: u64 = 325;
    #[error] const E_SENDER_IS_EVAL_BETTORS: u64 = 328;
    #[error] const E_BALANCE_NOT_EMPTY_POST_COMPLETION: u64 = 700;
    #[error] const E_FUNDS_NOT_CLAIMABLE: u64 = 701;
    #[error] const E_SPONSOR_ALREADY_CLAIMED: u64 = 702;
    #[error] const E_NOT_A_SPONSOR: u64 = 703;
    #[error] const E_NO_FUNDS_TO_CLAIM: u64 = 704;
    
    const FUNDING_PHASE_INVITATION_PENDING: u8 = 0;
    const FUNDING_PHASE_CONTENT_EVALUATION_BETTING: u8 = 1;
    const FUNDING_PHASE_CONTENT_EVALUATION_DISPUTE: u8 = 2;
    const FUNDING_PHASE_COMPLETED: u8 = 3;
    const FUNDING_PHASE_FAILED_EXPIRED: u8 = 4;
    const FUNDING_PHASE_FAILED_CONTENT_BETTING: u8 = 5;
    const FUNDING_PHASE_FAILED_DISPUTE: u8 = 6;
    
    public struct SponsorInfo has store {
        sponsor_address: address,
        request: vector<u8>, // Optional request/message from sponsor
        amount_usdc: u64
    }
    
    /// Stored information about a conversation participant
    public struct ConversationParticipant has store, drop, copy {
        social_id: vector<u8>,
        role: u8, // ConversationRole
        // Absolute share amount calculated at creation
        absolute_share_usdc: u64,
        invitation_accepted: bool,
        payout_address:Option<address>
    }
    
    /// The main Funding object, representing a single funding instance.
    public struct Funding has key, store {
        id: UID,
        title: vector<u8>,
        description: vector<u8>,
        funding_type: u8, // FundingType
        phase: u8, // FundingPhase
        expiration_timestamp_ms: u64,
        betting_deadline_ms: u64,
        dispute_deadline_ms: u64,
        
        usdc_balance: Balance<USDC>, // Holds the funding amount
        total_funding_usdc: u64, // Tracks total sponsored amount over time
        sponsors_table: Table<address, SponsorInfo>,
        participants: vector<ConversationParticipant>,
        funds_claimable_for_sponsors: bool,

        // New fields for sponsor claim tracking
        sponsor_count: u64,
        claimed_sponsor_count: u64,

        // Voting stateW
        total_content_evaluators: u64, // Set at creation from roles state
        approved_vote_list: VecSet<address>,
        not_approved_vote_list: VecSet<address>,

        // Betting state
        evaluation_bettor: Option<address>,
        evaluation_bet_balance: Balance<USDC>,
        disputing_bettor: Option<address>,
        disputing_bet_balance: Balance<USDC>
    }

    // --- Funding Creation & Management ---

    /// Create a new funding instance.
    public entry fun create_funding(
        admin_state: &FundingAdminState, 
        initial_sponsor_coin: Coin<USDC>,
        initial_sponsor_address: address,
        funding_type: u8,
        title: vector<u8>,
        description: vector<u8>,
        expiration_timestamp_ms: u64,
        participants_social_ids: vector<vector<u8>>,
        participants_share_multipliers_bps: vector<u64>,
        participants_roles: vector<u8>,
        _clock: &Clock,
        ctx: &mut TxContext
    ) {
        let sender = tx_context::sender(ctx);
        let funding_roles = funding_admin::get_roles(admin_state);
        assert!(funding_roles::is_funding_creator(funding_roles, sender), E_NOT_FUNDING_CREATOR);
        assert!(vector::length(&participants_social_ids) > 0, E_EMPTY_PARTICIPANTS_LIST);
        let max_funding_type = funding_admin::get_max_funding_type(admin_state);
        assert!(funding_type <= max_funding_type, E_INVALID_FUNDING_TYPE);

        // Ensure all participant vectors have the same length
        let participant_count = vector::length(&participants_social_ids);
        assert!(vector::length(&participants_share_multipliers_bps) == participant_count, E_INVALID_PARTICIPANT_MULTIPLIER);
        assert!(vector::length(&participants_roles) == participant_count, E_INVALID_PARTICIPANT_MULTIPLIER);

        let initial_amount = coin::value(&initial_sponsor_coin);

        let initial_sponsor_info = SponsorInfo {
            sponsor_address: initial_sponsor_address,
            request: vector::empty<u8>(),
            amount_usdc: initial_amount
        };
        let mut sponsors_table = table::new<address, SponsorInfo>(ctx);
        table::add(&mut sponsors_table, initial_sponsor_address, initial_sponsor_info);

        // Create participant list and calculate absolute shares
        let mut participants = vector::empty<ConversationParticipant>();
        let mut total_multiplier_bps = 0u64;
        let mut i = 0u64;
        let max_participant_role = funding_admin::get_max_participant_role(admin_state);
        while (i < participant_count) {
            let share_multiplier_bps = *vector::borrow(&participants_share_multipliers_bps, i);
            assert!(share_multiplier_bps <= BASIS_POINTS_MAX, E_INVALID_PARTICIPANT_MULTIPLIER);
            let role = *vector::borrow(&participants_roles, i);
            assert!(role <= max_participant_role, E_INVALID_CONVERSATION_ROLE);
            total_multiplier_bps = total_multiplier_bps + share_multiplier_bps;
            i = i + 1;
        };
        
        // Ensure total multiplier doesn't exceed 100%
        assert!(total_multiplier_bps <= BASIS_POINTS_MAX, E_INVALID_PARTICIPANT_MULTIPLIER);

        i = 0u64;
        while (i < participant_count) {
            let social_id = *vector::borrow(&participants_social_ids, i);
            let share_multiplier_bps = *vector::borrow(&participants_share_multipliers_bps, i);
            let role = *vector::borrow(&participants_roles, i);
            
            // Calculate absolute share based on initial funding amount
            let share = ((share_multiplier_bps as u128) * (initial_amount as u128) / (BASIS_POINTS_MAX as u128)) as u64;

            let participant = ConversationParticipant {
                social_id,
                role,
                absolute_share_usdc: share,
                invitation_accepted: false,
                payout_address: option::none()
            };
            vector::push_back(&mut participants, participant);
            i = i + 1;
        };
        
        // Get total number of content evaluators from the roles state
        let roles_state = funding_admin::get_roles(admin_state);
        let content_evaluator_role = funding_roles::content_evaluator_role();
        let total_evaluators = funding_roles::count_role_members(roles_state, content_evaluator_role);

        // Create the Funding object
        let funding = Funding {
            id: object::new(ctx),
            title,
            description,
            funding_type,
            phase: FUNDING_PHASE_INVITATION_PENDING,
            expiration_timestamp_ms,
            betting_deadline_ms: 0,
            dispute_deadline_ms: 0,
            usdc_balance: coin::into_balance(initial_sponsor_coin),
            total_funding_usdc: initial_amount,
            sponsors_table,
            participants,
            funds_claimable_for_sponsors: false,
            total_content_evaluators: total_evaluators,
            approved_vote_list: vec_set::empty<address>(),
            not_approved_vote_list: vec_set::empty<address>(),
            evaluation_bettor: option::none(),
            evaluation_bet_balance: balance::zero<USDC>(),
            disputing_bettor: option::none(),
            disputing_bet_balance: balance::zero<USDC>(),
            sponsor_count: 1,
            claimed_sponsor_count: 0,
        };

        // Make the funding object shared so participants/evaluators can interact
        transfer::share_object(funding);
    }

    /// Allows a participant (identified by social_id) to accept their invitation.
    public entry fun participant_accepts_invitation(
        admin_state: &mut FundingAdminState, 
        funding: &mut Funding, 
        staking_state_ref: &mut StakingModuleState,
        participant_social_id: vector<u8>,
        payout_address: address,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        let roles_state = funding_admin::get_roles(admin_state);
        let sender = tx_context::sender(ctx);
        assert!(funding_roles::is_funding_facilitator(roles_state, sender), E_NOT_FUNDING_FACILITATOR);
        assert!(funding.phase == FUNDING_PHASE_INVITATION_PENDING, E_WRONG_FUNDING_PHASE);

        let participant_idx = find_participant_idx(&funding.participants, &participant_social_id);
        assert!(option::is_some(&participant_idx), E_PARTICIPANT_NOT_FOUND);
        
        let idx = option::destroy_some(participant_idx);
        let participant = vector::borrow_mut(&mut funding.participants, idx);

        assert!(!participant.invitation_accepted, E_ALREADY_ACCEPTED);
        participant.invitation_accepted = true;
        participant.payout_address = option::some(payout_address);

        // Check if this acceptance triggers a phase transition
        try_transit_to_next_phase(funding, admin_state, staking_state_ref,  clock, ctx);
    }

    /// Add more funds to an existing funding instance.
    public entry fun add_sponsorship(
        funding: &mut Funding, 
        sponsor_coin: Coin<USDC>, 
        sponsor_request: vector<u8>,
        ctx: &mut TxContext
    ) {
        assert!(is_sponsorable(funding), E_FUNDING_NOT_SPONSORABLE);

        let sender = tx_context::sender(ctx);
        let amount = coin::value(&sponsor_coin);

        if (table::contains(&funding.sponsors_table, sender)) {
            // Sponsor exists, update their info and amount
            let existing_sponsor_info = table::borrow_mut(&mut funding.sponsors_table, sender);
            existing_sponsor_info.amount_usdc = existing_sponsor_info.amount_usdc + amount;
            existing_sponsor_info.request = sponsor_request; // Replace request
        } else {
            // New sponsor, increment count and add their info
            funding.sponsor_count = funding.sponsor_count + 1;
            let new_sponsor_info = SponsorInfo {
                sponsor_address: sender,
                request: sponsor_request,
                amount_usdc: amount
            };
            table::add(&mut funding.sponsors_table, sender, new_sponsor_info);
        };

        funding.total_funding_usdc = funding.total_funding_usdc + amount;
        balance::join(&mut funding.usdc_balance, coin::into_balance(sponsor_coin));
    }

    /// Places an evaluation bet on the funding.
    public entry fun place_evaluation_bet(
        funding: &mut Funding,
        admin_state: &FundingAdminState,
        staking_state: &mut StakingModuleState,
        bet_coin: Coin<USDC>,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        assert!(funding.phase == FUNDING_PHASE_CONTENT_EVALUATION_BETTING, E_WRONG_FUNDING_PHASE);

        let current_time_ms = clock::timestamp_ms(clock);
        assert!(current_time_ms < funding.betting_deadline_ms, E_DEADLINE_REACHED);
        assert!(option::is_none(&funding.evaluation_bettor) || balance::value(&funding.evaluation_bet_balance) == 0, 
        E_EVALUATION_BET_ALREADY_PLACED);

        let sender = tx_context::sender(ctx);

        let bet_value = coin::value(&bet_coin);
        let min_bet = funding_admin::get_min_bet(admin_state);
        let max_bet = funding_admin::get_max_bet(admin_state);
        assert!(bet_value >= min_bet && bet_value <= max_bet, E_INVALID_BET_AMOUNT);

        funding.evaluation_bettor = option::some(sender);
        funding.evaluation_bet_balance.join(coin::into_balance(bet_coin));

        funding.betting_deadline_ms = current_time_ms + funding_admin::get_betting_timeframe(admin_state);

        try_transit_to_next_phase(funding, admin_state, staking_state, clock, ctx);
    }

    /// Places a disputing-evaluation bet on the funding.
    public entry fun place_disputing_evaluation_bet(
        funding: &mut Funding,
        admin_state: &FundingAdminState,
        staking_state: &mut StakingModuleState,
        disputing_bet_coin: Coin<USDC>,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        assert!(funding.phase == FUNDING_PHASE_CONTENT_EVALUATION_BETTING, E_WRONG_FUNDING_PHASE);
        let current_time_ms = clock::timestamp_ms(clock);
        assert!(current_time_ms < funding.betting_deadline_ms, E_DEADLINE_REACHED);

        assert!(option::is_some(&funding.evaluation_bettor) && balance::value(&funding.evaluation_bet_balance) > 0, 
        E_NO_EVALUATION_BET_TO_DISPUTE);

        assert!(option::is_none(&funding.disputing_bettor) || balance::value(&funding.disputing_bet_balance) == 0, 
        E_DISPUTING_BET_ALREADY_PLACED);

        let sender = tx_context::sender(ctx);
        assert!(*option::borrow(&funding.evaluation_bettor) != sender, E_SENDER_IS_EVAL_BETTORS);

        let disputing_bet_value = coin::value(&disputing_bet_coin);
        let expected_bet_value = balance::value(&funding.evaluation_bet_balance);
        assert!(disputing_bet_value >= expected_bet_value, E_DISPUTING_BET_WRONG_AMOUNT);

        funding.disputing_bettor = option::some(sender);
        funding.disputing_bet_balance.join(coin::into_balance(disputing_bet_coin));

        try_transit_to_next_phase(funding, admin_state, staking_state, clock, ctx);
    }

    /// Allows anyone to attempt to transition the funding phase (e.g., after a deadline).
    public entry fun force_phase_transition_check(
        admin_state: &mut FundingAdminState, 
        funding: &mut Funding, 
        staking_state: &mut StakingModuleState,
        clock: &Clock,
        ctx: &mut TxContext        
    ) {
         try_transit_to_next_phase(funding, admin_state, staking_state,clock, ctx);
    }

    /// Allows a content evaluator to vote on the submitted content.
    public entry fun vote_on_content(
        admin_state: &mut FundingAdminState, 
        funding: &mut Funding, 
        staking_state: &mut StakingModuleState,
        approve: bool,
        clock: &Clock,
        ctx: &mut TxContext
    ) {      
        assert!(funding.phase == FUNDING_PHASE_CONTENT_EVALUATION_DISPUTE, E_WRONG_FUNDING_PHASE);
        let sender = tx_context::sender(ctx);
        assert!(funding_roles::is_content_evaluator(funding_admin::get_roles(admin_state), sender), E_NOT_CONTENT_EVALUATOR);

        
        let current_time_ms = clock::timestamp_ms(clock);
        assert!(current_time_ms < funding.dispute_deadline_ms, E_DEADLINE_REACHED);

        // Check if already voted
        assert!(!vec_set::contains(&funding.approved_vote_list, &sender), E_ALREADY_VOTED);
        assert!(!vec_set::contains(&funding.not_approved_vote_list, &sender), E_ALREADY_VOTED);

        if (approve) {
            vec_set::insert(&mut funding.approved_vote_list, sender);
        } else {
            vec_set::insert(&mut funding.not_approved_vote_list, sender);
        };

        try_transit_to_next_phase(funding, admin_state,  staking_state, clock, ctx);
    }

    // --- Internal Logic ---

    /// Checks conditions and potentially transitions the funding to the next phase.
    fun try_transit_to_next_phase(
        funding: &mut Funding, 
        admin_state: &FundingAdminState,
        staking_state: &mut StakingModuleState,
        clock: &Clock, 
        ctx: &mut TxContext
    ) {
        let current_phase = funding.phase;
        let current_time_ms = clock::timestamp_ms(clock);

        if (current_phase == FUNDING_PHASE_INVITATION_PENDING) {
            // Check expiration
            if (current_time_ms >= funding.expiration_timestamp_ms) {
                refund_bets(funding, ctx);
                return_funds(funding);
                funding.phase = FUNDING_PHASE_FAILED_EXPIRED;
                return
            };
            
            // Check if all participants accepted
            if (all_participants_accepted(&funding.participants)) {
                funding.phase = FUNDING_PHASE_CONTENT_EVALUATION_BETTING;
                funding.betting_deadline_ms = current_time_ms + funding_admin::get_betting_timeframe(admin_state);
                return
            }
        } else if (current_phase == FUNDING_PHASE_CONTENT_EVALUATION_BETTING) {
            process_transit_for_evaluation_betting(funding, admin_state, staking_state, clock, ctx);
        } else if (current_phase == FUNDING_PHASE_CONTENT_EVALUATION_DISPUTE) {
            process_transit_for_evaluation_dispute(funding, admin_state, staking_state, clock, ctx);
        }
    }

    fun process_transit_for_evaluation_betting(
        funding: &mut Funding,
        admin_state: &FundingAdminState,
        staking_state: &mut StakingModuleState,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        let eval_bet_exists = option::is_some(&funding.evaluation_bettor) && balance::value(&funding.evaluation_bet_balance) > 0;
        let dispute_bet_exists = option::is_some(&funding.disputing_bettor) && balance::value(&funding.disputing_bet_balance) > 0;
        let current_time_ms = clock::timestamp_ms(clock); 

        if (eval_bet_exists && dispute_bet_exists) {
            funding.phase = FUNDING_PHASE_CONTENT_EVALUATION_DISPUTE;
            funding.dispute_deadline_ms = current_time_ms + funding_admin::get_dispute_timeframe(admin_state);
            return
        };

        if (funding.betting_deadline_ms > 0 && current_time_ms >= funding.betting_deadline_ms) {
            if (eval_bet_exists) {
                let eval_bettor_addr: address = option::destroy_some(funding.evaluation_bettor);
                let eval_bet_stake = balance::withdraw_all(&mut funding.evaluation_bet_balance);
                if (balance::value(&eval_bet_stake) > 0) { // Ensure there is balance to transfer
                    transfer::public_transfer(coin::from_balance(eval_bet_stake, ctx), eval_bettor_addr);
                } else {
                    balance::destroy_zero(eval_bet_stake); // Destroy zero balance if nothing to transfer
                };
                complete_funding(funding, admin_state, staking_state, ctx); 
                return
            } else { 
                refund_bets(funding, ctx);
                return_funds(funding); 
                funding.phase = FUNDING_PHASE_FAILED_CONTENT_BETTING;
                return
            }
        }
    }

    fun process_transit_for_evaluation_dispute(
        funding: &mut Funding,
        admin_state: &FundingAdminState,
        staking_state: &mut StakingModuleState,
        clock: &Clock,
        ctx: &mut TxContext
    ) {
        let current_time_ms = clock::timestamp_ms(clock);

        if (current_time_ms >= funding.dispute_deadline_ms) {
            let approved_votes = vec_set::size(&funding.approved_vote_list);
            let not_approved_votes = vec_set::size(&funding.not_approved_vote_list);

            if (approved_votes <= not_approved_votes) {
                refund_bets_to_disputing_bettor(funding, ctx);
                return_funds(funding); 
                funding.phase = FUNDING_PHASE_FAILED_DISPUTE;

            } else {
                refund_bets_to_evaluation_bettor(funding, ctx) ;   
                complete_funding(funding, admin_state, staking_state, ctx); 
            };
        }
    }


    fun complete_funding(
        funding: &mut Funding, 
        admin_state: &FundingAdminState,
        staking_state: &mut StakingModuleState,
        ctx: &mut TxContext
    ) {
        let total_balance_value = balance::value(&funding.usdc_balance);

        if (total_balance_value == 0) {
            funding.phase = FUNDING_PHASE_COMPLETED;
            return
        };

        let protocol_fee_bps = funding_admin::get_protocol_fee_bps(admin_state);
        let protocol_fee_amount = (((total_balance_value as u128) * (protocol_fee_bps as u128)) / (BASIS_POINTS_MAX as u128)) as u64;
        let amount_for_participants = total_balance_value - protocol_fee_amount;
        let mut amount_actually_distributed_to_participants = 0u64;

        let mut total_absolute_shares_for_accepted_participants = 0u128;
        let mut i = 0u64;
        let num_participants = vector::length(&funding.participants);
        while (i < num_participants) {
            let participant = vector::borrow(&funding.participants, i);
            if (participant.invitation_accepted) {
                total_absolute_shares_for_accepted_participants = total_absolute_shares_for_accepted_participants + (participant.absolute_share_usdc as u128);
            };
            i = i + 1;
        };

        if (total_absolute_shares_for_accepted_participants > 0 && amount_for_participants > 0) {
            i = 0u64;
            let mut remaining_for_participants_distribution = amount_for_participants;
            while (i < num_participants) {
                let participant = vector::borrow(&funding.participants, i);
                if (participant.invitation_accepted && participant.absolute_share_usdc > 0) {
                    let ideal_payout_u128 =
                        ((participant.absolute_share_usdc as u128)
                        * (amount_for_participants as u128)) // Use original amount_for_participants for proportion
                        / total_absolute_shares_for_accepted_participants;
                    let mut actual_payout = ideal_payout_u128 as u64;

                    if (actual_payout > remaining_for_participants_distribution) {
                        actual_payout = remaining_for_participants_distribution;
                    };
                    
                    let current_pot_balance = balance::value(&funding.usdc_balance);
                    if (actual_payout > current_pot_balance) {
                        actual_payout = current_pot_balance;
                    };

                    if (actual_payout > 0) {
                        let split_bal = balance::split(&mut funding.usdc_balance, actual_payout);
                        let reward_coin = coin::from_balance(split_bal, ctx);
                        let receiver_address = *option::borrow(&participant.payout_address);
                        transfer::public_transfer(reward_coin, receiver_address);
                        
                        amount_actually_distributed_to_participants = amount_actually_distributed_to_participants + actual_payout;
                        remaining_for_participants_distribution = remaining_for_participants_distribution - actual_payout;
                    };
                };
                if (remaining_for_participants_distribution == 0) {
                    break
                };
                i = i + 1;
            };
        };

        let protocol_fee_collected_balance = balance::withdraw_all(&mut funding.usdc_balance);
        let actual_protocol_fee_collected_amount = balance::value(&protocol_fee_collected_balance);

        if (actual_protocol_fee_collected_amount > 0) {
            let fee_coin = coin::from_balance(protocol_fee_collected_balance, ctx);
            convo_staking::deposit(staking_state, fee_coin, ctx);
        } else {
            balance::destroy_zero(protocol_fee_collected_balance);
        };

        assert!(balance::value(&funding.usdc_balance) == 0, E_BALANCE_NOT_EMPTY_POST_COMPLETION);
        funding.phase = FUNDING_PHASE_COMPLETED;
    }

    /// Returns all funds to sponsors.
    fun return_funds(funding: &mut Funding) {

        funding.funds_claimable_for_sponsors = true;
    }
    fun refund_bets(funding: &mut Funding, ctx: &mut TxContext) {
        refund_bettor(&mut funding.evaluation_bet_balance, ctx, &funding.evaluation_bettor);
        refund_bettor(&mut funding.disputing_bet_balance, ctx, &funding.disputing_bettor);

        if(option::is_some(&funding.evaluation_bettor)) {
            option::destroy_some(funding.evaluation_bettor);
        };
        if(option::is_some(&funding.disputing_bettor)) {
            option::destroy_some(funding.disputing_bettor);
        };
    }

    fun refund_bettor(bet_balance: &mut Balance<USDC>, ctx: &mut TxContext, bettor: &Option<address>) {
        if (option::is_some(bettor)) {
            let bettor_addr: address = *option::borrow(bettor);
            let bet_balance_val = balance::withdraw_all(bet_balance);
            if (balance::value(&bet_balance_val) > 0) { // Ensure there is balance to transfer
                transfer::public_transfer(coin::from_balance(bet_balance_val, ctx), bettor_addr);
            } else {
                balance::destroy_zero(bet_balance_val); // Destroy zero balance if nothing to transfer
            }
        };
    }

    fun refund_bets_to_target(funding: &mut Funding, ctx: &mut TxContext, target_addr: address) {
        let mut evaluation_bet_balance_val = balance::withdraw_all(&mut funding.evaluation_bet_balance);
        let disputing_bet_balance_val = balance::withdraw_all(&mut funding.disputing_bet_balance);
        if (balance::value(&evaluation_bet_balance_val) > 0 || balance::value(&disputing_bet_balance_val) > 0) {
            balance::join(&mut evaluation_bet_balance_val, disputing_bet_balance_val);
            transfer::public_transfer(coin::from_balance(evaluation_bet_balance_val, ctx), target_addr);
        } else {
            balance::destroy_zero(evaluation_bet_balance_val); // Destroy zero balance if nothing to transfer
            balance::destroy_zero(disputing_bet_balance_val); // Destroy zero balance if nothing to transfer
        }
    }

    fun refund_bets_to_evaluation_bettor(funding: &mut Funding, ctx: &mut TxContext) {
        if(option::is_some(&funding.evaluation_bettor)) {
            let target_address = *option::borrow(&funding.evaluation_bettor);
            refund_bets_to_target(funding, ctx, target_address);
        }
    }

    fun refund_bets_to_disputing_bettor(funding: &mut Funding, ctx: &mut TxContext) {
        if(option::is_some(&funding.disputing_bettor)) {
            let target_address = *option::borrow(&funding.disputing_bettor);
            refund_bets_to_target(funding, ctx, target_address);
        }
    }

    // --- Helper Functions ---

    fun find_participant_idx(participants: &vector<ConversationParticipant>, social_id: &vector<u8>): Option<u64> {
        let mut i = 0u64;
        while (i < vector::length(participants)) {
            let p = vector::borrow(participants, i);
            if (&p.social_id == social_id) {
                return option::some(i)
            };
            i = i + 1;
        };
        option::none()
    }

    fun all_participants_accepted(participants: &vector<ConversationParticipant>): bool {
        let mut i = 0u64;
        while (i < vector::length(participants)) {
            if (!vector::borrow(participants, i).invitation_accepted) {
                return false
            };
            i = i + 1;
        };
        true
    }

    fun is_sponsorable(funding: &Funding): bool {
        let phase = funding.phase;
        phase == FUNDING_PHASE_INVITATION_PENDING || 
        phase == FUNDING_PHASE_CONTENT_EVALUATION_BETTING ||
        phase == FUNDING_PHASE_CONTENT_EVALUATION_DISPUTE
    }

    // --- View Functions ---

    public fun get_funding_phase(funding: &Funding): u8 {
        funding.phase
    }

    public fun get_participant_info(funding: &Funding, social_id: vector<u8>): Option<ConversationParticipant> {
        let maybe_idx = find_participant_idx(&funding.participants, &social_id);
        if (option::is_some(&maybe_idx)) {
            option::some(*vector::borrow(&funding.participants, option::destroy_some(maybe_idx)))
        } else {
            option::none()
        }
    }

    /// Allows a sponsor to claim their proportional share of refundable funds.
    public entry fun claim_sponsor_funds(
        funding: &mut Funding,
        staking_state: &mut StakingModuleState,
        ctx: &mut TxContext
    ) {
        assert!(funding.funds_claimable_for_sponsors, E_FUNDS_NOT_CLAIMABLE);
        
        let sender = tx_context::sender(ctx);
        assert!(table::contains(&funding.sponsors_table, sender), E_NOT_A_SPONSOR);

        let sponsor_info = table::borrow_mut(&mut funding.sponsors_table, sender);
        assert!(sponsor_info.amount_usdc > 0, E_SPONSOR_ALREADY_CLAIMED);

        assert!(funding.total_funding_usdc > 0, E_NO_FUNDS_TO_CLAIM);

        let total_refundable_balance = balance::value(&funding.usdc_balance);
        assert!(total_refundable_balance > 0, E_NO_FUNDS_TO_CLAIM);

        let payout_amount = sponsor_info.amount_usdc;

        let final_payout = if (payout_amount > total_refundable_balance) { 
                                    total_refundable_balance 
                                } else { 
                                    payout_amount 
                                };

        if (final_payout > 0) {
            sponsor_info.amount_usdc = 0; 
            funding.claimed_sponsor_count = funding.claimed_sponsor_count + 1;

            let coin_to_return = coin::from_balance(balance::split(&mut funding.usdc_balance, final_payout), ctx);
            transfer::public_transfer(coin_to_return, sender);
        } else {
                // Payout is 0, but they were a valid sponsor. Mark as processed.
            sponsor_info.amount_usdc = 0;
            funding.claimed_sponsor_count = funding.claimed_sponsor_count + 1;
        };

        // Dust collection logic: if this was the last sponsor to claim, collect any remaining dust.
        if (funding.funds_claimable_for_sponsors && funding.claimed_sponsor_count >= funding.sponsor_count) {
            let remaining_dust_value = balance::value(&funding.usdc_balance);
            if (remaining_dust_value > 0) {
                let dust_balance = balance::withdraw_all(&mut funding.usdc_balance);
                if (balance::value(&dust_balance) > 0) { // Defensive check
                    let dust_coin = coin::from_balance(dust_balance, ctx);
                    convo_staking::deposit(staking_state, dust_coin, ctx);
                } else {
                    balance::destroy_zero(dust_balance); // Should not happen if remaining_dust_value > 0
                }
            }
        }
    }
} 