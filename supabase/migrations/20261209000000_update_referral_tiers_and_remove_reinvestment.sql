-- Migration: Update Referral Tiers, Enforce First-Deposit-Only Referral Payouts, and Remove Reinvestment
-- 1. Ensure referral_bonus_paid column exists on public.investments
ALTER TABLE public.investments ADD COLUMN IF NOT EXISTS referral_bonus_paid BOOLEAN DEFAULT FALSE;

-- Mark any investments that already generated a referral transaction as referral_bonus_paid
UPDATE public.investments i
SET referral_bonus_paid = true
WHERE COALESCE(i.referral_bonus_paid, false) = false
  AND (
    EXISTS (
      SELECT 1 FROM public.transactions t
      WHERE t.type = 'referral'
        AND t.reference LIKE ('REF-' || i.id || '-%')
    )
    OR (i.commission_paid = true AND COALESCE(i.claimed_amount, 0) < (i.amount * 1.25))
  );

-- 2. Remove reinvestment RPC functions entirely
DROP FUNCTION IF EXISTS public.reinvest_capital_from_balance(UUID, UUID);
DROP FUNCTION IF EXISTS public.reinvest_investment(UUID, UUID, NUMERIC, NUMERIC);

-- 3. Update handle_referral_bonus() with new tiers and strict first-investment-only enforcement
-- Tiers:
--   0-2 active referrals  -> 0%
--   3-4 active referrals  -> 5%
--   5-7 active referrals  -> 10%
--   8-15 active referrals -> 15%
--   16+ active referrals  -> 20%
-- Rules:
--   - Paid only ONCE per referred user (only on their 1st approved active investment).
--   - Reinvestments (if any legacy row exists with reinvested = true) never pay referral bonuses.
--   - Paid from the referred user's invested amount (NEW.amount * v_bonus_percent / 100).
CREATE OR REPLACE FUNCTION public.handle_referral_bonus()
RETURNS TRIGGER AS $$
DECLARE
    v_referrer_id UUID;
    v_active_referrals_count INTEGER;
    v_bonus_percent NUMERIC := 0;
    v_bonus_amount NUMERIC := 0;
    v_investor_name TEXT;
    v_already_rewarded BOOLEAN := false;
BEGIN
    -- Only process when an investment becomes 'active'
    IF (TG_OP = 'INSERT' AND NEW.status = 'active') OR
       (TG_OP = 'UPDATE' AND (OLD.status IS DISTINCT FROM NEW.status) AND NEW.status = 'active') THEN

        -- Guard against duplicate processing on the same investment
        IF COALESCE(NEW.referral_bonus_paid, false) = true THEN
            RETURN NEW;
        END IF;

        -- Lock investor's profile row to serialize concurrent investment approvals for the same user
        SELECT referred_by INTO v_referrer_id
        FROM public.profiles
        WHERE id = NEW.user_id
        FOR UPDATE;

        -- Ensure investor's profile has has_invested set to true
        UPDATE public.profiles
        SET has_invested = true
        WHERE id = NEW.user_id;

        -- Check if there is a valid referrer (block self-referral)
        IF v_referrer_id IS NOT NULL AND v_referrer_id != NEW.user_id THEN

            -- Check if this is NOT the referred user's first approved investment or is a reinvestment
            SELECT (
                COALESCE(NEW.reinvested, false) = true
                OR EXISTS (
                    SELECT 1 FROM public.investments
                    WHERE user_id = NEW.user_id
                      AND id != NEW.id
                      AND status IN ('active', 'completed')
                )
                OR EXISTS (
                    SELECT 1 FROM public.transactions
                    WHERE type = 'referral'
                      AND referred_user_id = NEW.user_id
                )
            ) INTO v_already_rewarded;

            IF v_already_rewarded THEN
                UPDATE public.investments
                SET referral_bonus_paid = true
                WHERE id = NEW.id;
                RETURN NEW;
            END IF;

            -- Lock referrer's profile row to serialize concurrent referral activations under the same referrer
            PERFORM 1 FROM public.profiles WHERE id = v_referrer_id FOR UPDATE;

            -- Count distinct referred users with at least one approved ('active' or 'completed') investment
            SELECT COUNT(DISTINCT user_id) INTO v_active_referrals_count
            FROM public.investments
            WHERE status IN ('active', 'completed')
              AND user_id IN (
                  SELECT id FROM public.profiles WHERE referred_by = v_referrer_id
              );

            -- Determine bonus percentage based on updated tiers:
            --   0-2  -> 0%
            --   3-4  -> 5%
            --   5-7  -> 10%
            --   8-15 -> 15%
            --   16+  -> 20%
            IF v_active_referrals_count >= 3 AND v_active_referrals_count <= 4 THEN
                v_bonus_percent := 5;
            ELSIF v_active_referrals_count >= 5 AND v_active_referrals_count <= 7 THEN
                v_bonus_percent := 10;
            ELSIF v_active_referrals_count >= 8 AND v_active_referrals_count <= 15 THEN
                v_bonus_percent := 15;
            ELSIF v_active_referrals_count >= 16 THEN
                v_bonus_percent := 20;
            ELSE
                v_bonus_percent := 0;
            END IF;

            -- Credit bonus if eligible
            IF v_bonus_percent > 0 AND NEW.amount > 0 THEN
                v_bonus_amount := (NEW.amount * v_bonus_percent) / 100;

                SELECT COALESCE(NULLIF(TRIM(first_name || ' ' || last_name), ''), username, 'Referral')
                INTO v_investor_name
                FROM public.profiles
                WHERE id = NEW.user_id;

                INSERT INTO public.transactions (
                    user_id,
                    type,
                    amount,
                    status,
                    description,
                    reference,
                    referred_user_id
                ) VALUES (
                    v_referrer_id,
                    'referral',
                    v_bonus_amount,
                    'completed',
                    v_bonus_percent || '% Commission from ' || v_investor_name || '''s first trade',
                    'REF-' || NEW.id || '-' || extract(epoch from now())::text,
                    NEW.user_id
                );

                UPDATE public.profiles
                SET referral_earnings = COALESCE(referral_earnings, 0) + v_bonus_amount
                WHERE id = v_referrer_id;
            END IF;

            -- Always mark investment as processed (even at 0% for referrals #1 and #2) so it never pays retroactively
            UPDATE public.investments
            SET referral_bonus_paid = true
            WHERE id = NEW.id;
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DROP TRIGGER IF EXISTS on_investment_activated_referral ON public.investments;
CREATE TRIGGER on_investment_activated_referral
    AFTER INSERT OR UPDATE ON public.investments
    FOR EACH ROW
    EXECUTE FUNCTION public.handle_referral_bonus();

-- 4. Update get_referral_data with the new tier thresholds and SECURITY DEFINER protection
CREATE OR REPLACE FUNCTION public.get_referral_data(p_user_id uuid)
RETURNS json AS $$
DECLARE
    v_active_count INTEGER;
    v_total_signups INTEGER;
    v_current_tier TEXT;
    v_next_tier_req INTEGER;
    v_current_percent INTEGER;
    v_profile json;
    v_recent_referrals json;
    v_commission_earnings json;
BEGIN
    IF auth.uid() IS NULL OR (auth.uid() != p_user_id AND NOT public.is_admin(auth.uid())) THEN
        RAISE EXCEPTION 'Unauthorized: You can only view your own referral network.';
    END IF;

    PERFORM public.update_due_investments();

    SELECT COUNT(DISTINCT user_id) INTO v_active_count
    FROM public.investments
    WHERE status IN ('active', 'completed')
      AND user_id IN (SELECT id FROM public.profiles WHERE referred_by = p_user_id);

    SELECT COUNT(*) INTO v_total_signups
    FROM public.profiles
    WHERE referred_by = p_user_id;

    IF v_active_count < 3 THEN
        v_current_tier := 'Level 0';
        v_next_tier_req := 3;
        v_current_percent := 0;
    ELSIF v_active_count >= 3 AND v_active_count <= 4 THEN
        v_current_tier := 'Level 1';
        v_next_tier_req := 5;
        v_current_percent := 5;
    ELSIF v_active_count >= 5 AND v_active_count <= 7 THEN
        v_current_tier := 'Level 2';
        v_next_tier_req := 8;
        v_current_percent := 10;
    ELSIF v_active_count >= 8 AND v_active_count <= 15 THEN
        v_current_tier := 'Level 3';
        v_next_tier_req := 16;
        v_current_percent := 15;
    ELSE
        v_current_tier := 'Level 4 (Elite)';
        v_next_tier_req := 0;
        v_current_percent := 20;
    END IF;

    SELECT row_to_json(p) INTO v_profile
    FROM public.profiles p
    WHERE id = p_user_id;

    SELECT COALESCE(json_agg(json_build_object(
        'id', u.id,
        'name', COALESCE(NULLIF(TRIM(u.first_name || ' ' || u.last_name), ''), u.username, 'User'),
        'joinDate', u.created_at,
        'status', CASE
            WHEN EXISTS (SELECT 1 FROM public.investments WHERE user_id = u.id AND status IN ('active', 'completed')) THEN 'Active'
            WHEN EXISTS (SELECT 1 FROM public.investments WHERE user_id = u.id AND status = 'pending') THEN 'Pending Approval'
            ELSE 'Not Invested'
        END,
        'has_invested', EXISTS (SELECT 1 FROM public.investments WHERE user_id = u.id AND status IN ('active', 'completed')),
        'invested', COALESCE((SELECT sum(amount) FROM public.investments WHERE user_id = u.id AND status IN ('active', 'completed')), 0),
        'commission', COALESCE((SELECT sum(amount) FROM public.transactions WHERE user_id = p_user_id AND type = 'referral' AND referred_user_id = u.id), 0)
    ) ORDER BY u.created_at DESC), '[]'::json) INTO v_recent_referrals
    FROM public.profiles u
    WHERE u.referred_by = p_user_id;

    SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.created_at DESC), '[]'::json) INTO v_commission_earnings
    FROM public.transactions t
    WHERE t.user_id = p_user_id AND t.type = 'referral';

    RETURN json_build_object(
        'profile', v_profile,
        'referral_stats', json_build_object(
            'total_referrals', v_active_count,
            'active_referrals', v_active_count,
            'total_signups', v_total_signups,
            'pending_referrals', GREATEST(0, v_total_signups - v_active_count),
            'total_earned', COALESCE((SELECT sum(amount) FROM public.transactions WHERE user_id = p_user_id AND type = 'referral' AND status = 'completed'), 0),
            'currentLevel', v_current_tier,
            'currentPercent', v_current_percent,
            'nextTierReq', v_next_tier_req
        ),
        'recent_referrals', v_recent_referrals,
        'commission_earnings', v_commission_earnings
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

GRANT EXECUTE ON FUNCTION public.get_referral_data(uuid) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
