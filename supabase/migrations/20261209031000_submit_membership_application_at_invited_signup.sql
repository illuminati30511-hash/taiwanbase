CREATE OR REPLACE FUNCTION public.handle_new_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$

DECLARE

    v_mode text;
    v_code text;
    v_email text;
    v_display_name text;
    v_invite public.invite_codes%ROWTYPE;

BEGIN

    -- 1. 讀取伺服器端營運模式

    v_mode := public.get_site_setting(
        'operation_mode'
    ) #>> '{}';

    IF v_mode IS NULL
       OR v_mode NOT IN (
           'development',
           'public_beta',
           'production'
       ) THEN

        RAISE EXCEPTION '網站營運模式設定異常';

    END IF;

    -- 2. 檢查 Email

    v_email := lower(
        btrim(coalesce(NEW.email, ''))
    );

    IF v_email = '' THEN

        RAISE EXCEPTION '註冊必須提供 Email';

    END IF;

    -- 3. 整理會員暱稱

    v_display_name := coalesce(
        nullif(
            btrim(
                NEW.raw_user_meta_data
                ->> 'display_name'
            ),
            ''
        ),
        '新會員'
    );

    -- 4. 公開試營運模式
    -- 自動建立 L0 試用會員

    IF v_mode = 'public_beta' THEN

        INSERT INTO public.profiles (
            id,
            display_name,
            role,
            status,
            registration_source,
            email_verified_at
        )
        VALUES (
            NEW.id,
            v_display_name,
            'L0',
            'active',
            'public_beta',
            NULL
        );

        RETURN NEW;

    END IF;

    -- 5. 開發及正式營運模式
    -- 保留原有邀請碼驗證

    v_code := upper(
        btrim(
            coalesce(
                NEW.raw_user_meta_data
                ->> 'invite_code',
                ''
            )
        )
    );

    IF v_code = '' THEN

        RAISE EXCEPTION
            '註冊失敗：請提供邀請碼';

    END IF;

    -- 6. 鎖定邀請碼

    SELECT *
    INTO v_invite
    FROM public.invite_codes
    WHERE code = v_code
    FOR UPDATE;

    IF NOT FOUND THEN

        RAISE EXCEPTION
            '註冊失敗：邀請碼不存在';

    END IF;

    IF v_invite.revoked_at IS NOT NULL THEN

        RAISE EXCEPTION
            '註冊失敗：邀請碼已撤銷';

    END IF;

    IF NOT isfinite(v_invite.expires_at)
       OR v_invite.expires_at <= clock_timestamp() THEN

        RAISE EXCEPTION
            '註冊失敗：邀請碼已過期';

    END IF;

    IF v_invite.used_count
       >= v_invite.max_uses THEN

        RAISE EXCEPTION
            '註冊失敗：邀請碼使用次數已達上限';

    END IF;

    -- 7. 記錄邀請碼使用情況

    INSERT INTO public.invite_redemptions (
        invite_code_id,
        user_id
    )
    VALUES (
        v_invite.id,
        NEW.id
    );

    UPDATE public.invite_codes
    SET used_count = used_count + 1
    WHERE id = v_invite.id;

    -- 8. 建立待審核會員

    INSERT INTO public.profiles (
        id,
        display_name,
        role,
        status,
        registration_source,
        email_verified_at
    )
    VALUES (
        NEW.id,
        v_display_name,
        'L1',
        'pending',
        v_mode,
        NULL
    );

    -- Capture the completed signup form in the same transaction as the invitation.
    -- Older clients can still complete their application after signing in.
    IF NEW.raw_user_meta_data ? 'membership_application' THEN
        IF jsonb_typeof(NEW.raw_user_meta_data->'membership_application') IS DISTINCT FROM 'object'
           OR NEW.raw_user_meta_data#>'{membership_application,community_rules_agreement}' IS DISTINCT FROM 'true'::jsonb
           OR NEW.raw_user_meta_data#>'{membership_application,taiwan_values_agreement}' IS DISTINCT FROM 'true'::jsonb
           OR coalesce(char_length(btrim(NEW.raw_user_meta_data#>>'{membership_application,reason}')),0) NOT BETWEEN 1 AND 3000
           OR char_length(coalesce(NEW.raw_user_meta_data#>>'{membership_application,participation_experience}','')) > 5000 THEN
            RAISE EXCEPTION '請填寫申請理由並勾選必要同意';
        END IF;

        INSERT INTO public.membership_applications (
            user_id, reason, participation_experience, community_rules_agreement, taiwan_values_agreement
        ) VALUES (
            NEW.id,
            btrim(NEW.raw_user_meta_data#>>'{membership_application,reason}'),
            btrim(coalesce(NEW.raw_user_meta_data#>>'{membership_application,participation_experience}','')),
            true, true
        );
    END IF;

    RETURN NEW;

END;

$function$;

CREATE OR REPLACE FUNCTION public.review_membership_application(p_application_id uuid, p_decision text, p_review_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_admin_id uuid := auth.uid();
    v_user_id uuid;
    v_application public.membership_applications%ROWTYPE;
    v_target public.profiles%ROWTYPE;
    v_member_status text;
BEGIN

    IF v_admin_id IS NULL
       OR NOT public.has_management_permission(
           'membership.review'
       )
    THEN
        RAISE EXCEPTION '權限不足'
            USING ERRCODE = '42501';
    END IF;

    IF p_application_id IS NULL THEN
        RAISE EXCEPTION '未指定會員申請';
    END IF;

    IF p_decision IS NULL
       OR p_decision NOT IN ('approved', 'rejected')
    THEN
        RAISE EXCEPTION '無效的審核結果';
    END IF;

    IF char_length(coalesce(p_review_note, '')) > 3000
    THEN
        RAISE EXCEPTION '審核備註過長';
    END IF;

    -- 取得申請對象

    SELECT user_id
    INTO v_user_id
    FROM public.membership_applications
    WHERE id = p_application_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION '找不到會員申請';
    END IF;

    IF v_user_id = v_admin_id THEN
        RAISE EXCEPTION '不得審核自己的申請'
            USING ERRCODE = '42501';
    END IF;

    -- 固定順序鎖定操作者及目標會員

    PERFORM 1
    FROM public.profiles
    WHERE id IN (v_admin_id, v_user_id)
    ORDER BY id
    FOR UPDATE;

    -- 驗證管理權限及管理對象範圍

    PERFORM public.assert_management_target(
        v_user_id,
        'membership.review'
    );

    SELECT *
    INTO STRICT v_target
    FROM public.profiles
    WHERE id = v_user_id;

    -- L0 不得使用舊會員審核程序

    IF v_target.role = 'L0' THEN
        RAISE EXCEPTION
            '試用會員須透過正式會員轉正流程'
            USING ERRCODE = '42501';
    END IF;

    IF v_target.role IS DISTINCT FROM 'L1'
       OR v_target.status IS DISTINCT FROM 'pending'
       OR v_target.registration_source NOT IN (
           'legacy',
           'development',
           'production'
       )
    THEN
        RAISE EXCEPTION
            '會員資格不符合舊版審核條件'
            USING ERRCODE = '42501';
    END IF;

    IF p_decision = 'approved' AND NOT EXISTS (
        SELECT 1 FROM auth.users WHERE id = v_user_id AND email_confirmed_at IS NOT NULL
    ) THEN
        RAISE EXCEPTION '會員尚未完成 Email 驗證' USING ERRCODE = '42501';
    END IF;

    -- 鎖定申請並重新確認資料

    SELECT *
    INTO v_application
    FROM public.membership_applications
    WHERE id = p_application_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION '找不到會員申請';
    END IF;

    IF v_application.user_id
       IS DISTINCT FROM v_user_id
    THEN
        RAISE EXCEPTION '會員申請對象已變更';
    END IF;

    IF v_application.status
       IS DISTINCT FROM 'pending'
    THEN
        RAISE EXCEPTION '此申請已經審核';
    END IF;

    IF v_application.reviewed_by IS NOT NULL
       OR v_application.reviewed_at IS NOT NULL
       OR v_application.review_note IS NOT NULL
    THEN
        RAISE EXCEPTION '待審核申請包含異常審核紀錄';
    END IF;

    IF v_application.community_rules_agreement
       IS DISTINCT FROM true
       OR v_application.taiwan_values_agreement
       IS DISTINCT FROM true
    THEN
        RAISE EXCEPTION '會員申請尚未完成必要同意';
    END IF;

    IF char_length(btrim(v_application.reason))
       NOT BETWEEN 1 AND 3000
       OR char_length(
           v_application.participation_experience
       ) > 5000
    THEN
        RAISE EXCEPTION '會員申請內容不符合規範';
    END IF;

    -- 禁止藉由會員審核解除有效停權

    IF p_decision = 'approved'
       AND public.has_active_sanction(
           v_user_id,
           ARRAY[
               'temporary_suspend',
               'permanent_suspend'
           ]
       )
    THEN
        RAISE EXCEPTION
            '帳號仍有有效停權處分'
            USING ERRCODE = '42501';
    END IF;

    v_member_status := CASE
        WHEN p_decision = 'approved'
        THEN 'active'
        ELSE 'suspended'
    END;

    -- 保留原有審核結果及回傳格式

    UPDATE public.profiles
    SET status = v_member_status
    WHERE id = v_user_id
      AND role = 'L1'
      AND status = 'pending';

    IF NOT FOUND THEN
        RAISE EXCEPTION '會員狀態不符合審核條件';
    END IF;

    UPDATE public.membership_applications
    SET
        status = p_decision,
        reviewed_by = v_admin_id,
        reviewed_at = clock_timestamp(),
        review_note = p_review_note
    WHERE id = p_application_id
      AND status = 'pending';

    IF NOT FOUND THEN
        RAISE EXCEPTION '會員申請狀態已變更';
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'application_id', p_application_id,
        'decision', p_decision,
        'member_status', v_member_status
    );

END;
$function$;
