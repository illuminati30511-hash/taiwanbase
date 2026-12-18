CREATE OR REPLACE FUNCTION public.admin_create_invite_code(p_max_uses integer, p_assigned_to uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_admin_id uuid := auth.uid();
    v_code text;
    v_invite_bytes bytea;
    v_code_id uuid;
    v_expires_at timestamptz;
BEGIN

    -- 1. 驗證登入及核發權限

    IF v_admin_id IS NULL THEN
        RAISE EXCEPTION '請先登入'
            USING ERRCODE = '42501';
    END IF;

    PERFORM public.assert_management_permission(
        'invite.create'
    );

    -- 2. 驗證邀請人數

    IF p_max_uses IS NULL
       OR p_max_uses NOT BETWEEN 1 AND 10
    THEN

        RAISE EXCEPTION
            '邀請人數必須介於1至10';

    END IF;

    -- 3. 依固定順序鎖定相關會員

    PERFORM p.id
    FROM public.profiles p
    WHERE p.id = v_admin_id
       OR p.id = p_assigned_to
    ORDER BY p.id
    FOR UPDATE;

    -- 4. 鎖定後重新確認授權

    PERFORM public.assert_management_permission(
        'invite.create'
    );

    PERFORM public.assert_full_member(
        v_admin_id
    );

    -- 5. 驗證邀請碼核發對象

    IF p_assigned_to IS NULL THEN

        -- 未指定會員的邀請碼僅限 L5 核發

        IF public.is_founder()
           IS DISTINCT FROM true
        THEN

            RAISE EXCEPTION
                '僅最高管理員可以核發未指定會員的邀請碼'
                USING ERRCODE = '42501';

        END IF;

    ELSE

        -- 禁止一般管理員自行核發邀請碼

        IF p_assigned_to = v_admin_id THEN

            IF public.is_founder()
               IS DISTINCT FROM true
            THEN

                RAISE EXCEPTION
                    '不得自行核發邀請碼'
                    USING ERRCODE = '42501';

            END IF;

        ELSE

            PERFORM public.assert_management_target(
                p_assigned_to,
                'invite.create'
            );

        END IF;

        -- 排除 L0、待審核及停權會員

        PERFORM public.assert_full_member(
            p_assigned_to
        );

    END IF;

    -- 6. 產生邀請碼

    v_expires_at :=
        clock_timestamp() + interval '7 days';

    LOOP

        v_invite_bytes := pg_catalog.uuid_send(pg_catalog.gen_random_uuid());
        SELECT pg_catalog.string_agg(
            pg_catalog.substr('0123456789ABCDEFGHJKMNPQRSTVWXYZ',
                (pg_catalog.get_byte(v_invite_bytes, pos) & 31) + 1, 1),
            '' ORDER BY pos
        )
        INTO v_code
        FROM pg_catalog.unnest(ARRAY[0,1,2,3,4,5,7,9,10,11,12,13]) AS bytes(pos);
        v_code := pg_catalog.substr(v_code, 1, 4) || '-' ||
                  pg_catalog.substr(v_code, 5, 4) || '-' ||
                  pg_catalog.substr(v_code, 9, 4);

        INSERT INTO public.invite_codes (
            code,
            created_by,
            max_uses,
            used_count,
            expires_at,
            assigned_to
        )
        VALUES (
            v_code,
            v_admin_id,
            p_max_uses,
            0,
            v_expires_at,
            p_assigned_to
        )
        ON CONFLICT (code) DO NOTHING
        RETURNING id INTO v_code_id;

        EXIT WHEN FOUND;

    END LOOP;

    -- 7. 保留原有前端回傳格式
    -- 稽核由既有觸發器自動記錄

    RETURN jsonb_build_object(
        'success', true,
        'invite_code_id', v_code_id,
        'code', v_code,
        'max_uses', p_max_uses,
        'expires_at', v_expires_at
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.review_invite_code_request(p_request_id uuid, p_decision text, p_review_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_admin_id uuid := auth.uid();
    v_target_user_id uuid;
    v_request public.invite_code_requests%ROWTYPE;
    v_code text;
    v_invite_bytes bytea;
    v_code_id uuid;
    v_expires_at timestamptz;
    v_review_note text;
BEGIN

    -- 1. 驗證登入及審核權限

    IF v_admin_id IS NULL THEN

        RAISE EXCEPTION '請先登入'
            USING ERRCODE = '42501';

    END IF;

    PERFORM public.assert_management_permission(
        'invite.review'
    );

    -- 2. 驗證審核參數

    IF p_request_id IS NULL THEN
        RAISE EXCEPTION '無效的申請編號';
    END IF;

    IF p_decision IS NULL
       OR p_decision NOT IN (
           'approved',
           'rejected'
       )
    THEN

        RAISE EXCEPTION '無效的審核結果';

    END IF;

    v_review_note :=
        nullif(btrim(p_review_note), '');

    IF char_length(
        coalesce(v_review_note, '')
    ) > 3000 THEN

        RAISE EXCEPTION '審核備註過長';

    END IF;

    -- 3. 取得申請者身分

    SELECT r.user_id
    INTO v_target_user_id
    FROM public.invite_code_requests r
    WHERE r.id = p_request_id;

    IF NOT FOUND THEN

        RAISE EXCEPTION
            '找不到申請或無權審核'
            USING ERRCODE = '42501';

    END IF;

    -- 4. 禁止自行審核

    IF v_target_user_id = v_admin_id THEN

        RAISE EXCEPTION '不得審核自己的申請'
            USING ERRCODE = '42501';

    END IF;

    -- 5. 先鎖定會員，再鎖定申請

    PERFORM p.id
    FROM public.profiles p
    WHERE p.id = v_admin_id
       OR p.id = v_target_user_id
    ORDER BY p.id
    FOR UPDATE;

    PERFORM public.assert_management_target(
        v_target_user_id,
        'invite.review'
    );

    PERFORM public.assert_full_member(
        v_admin_id
    );

    SELECT *
    INTO v_request
    FROM public.invite_code_requests
    WHERE id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN

        RAISE EXCEPTION
            '找不到申請或無權審核'
            USING ERRCODE = '42501';

    END IF;

    -- 6. 鎖定後重新驗證申請狀態

    IF v_request.user_id
       IS DISTINCT FROM v_target_user_id
    THEN

        RAISE EXCEPTION '申請者資料已變更';

    END IF;

    IF v_request.status
       IS DISTINCT FROM 'pending'
       OR v_request.reviewed_by IS NOT NULL
       OR v_request.reviewed_at IS NOT NULL
       OR v_request.review_note IS NOT NULL
    THEN

        RAISE EXCEPTION
            '此申請已審核或狀態異常';

    END IF;

    -- 7. 駁回申請

    IF p_decision = 'rejected' THEN

        UPDATE public.invite_code_requests
        SET
            status = 'rejected',
            reviewed_by = v_admin_id,
            reviewed_at = clock_timestamp(),
            review_note = v_review_note
        WHERE id = p_request_id;

        RETURN jsonb_build_object(
            'success', true,
            'decision', 'rejected',
            'request_id', p_request_id
        );

    END IF;

    -- 8. 核准前確認申請者仍為正式會員

    PERFORM public.assert_full_member(
        v_target_user_id
    );

    IF v_request.requested_quantity IS NULL
       OR v_request.requested_quantity
          NOT BETWEEN 1 AND 10
    THEN

        RAISE EXCEPTION
            '邀請人數不符合規定';

    END IF;

    IF v_request.reason IS NULL
       OR char_length(btrim(v_request.reason))
          NOT BETWEEN 1 AND 3000
    THEN

        RAISE EXCEPTION
            '申請理由不符合規定';

    END IF;

    -- 9. 防止同一申請重複核發

    IF EXISTS (
        SELECT 1
        FROM public.invite_codes
        WHERE request_id = p_request_id
    ) THEN

        RAISE EXCEPTION
            '此申請已有邀請碼核發紀錄';

    END IF;

    -- 10. 產生邀請碼

    v_expires_at :=
        clock_timestamp() + interval '7 days';

    LOOP

        v_invite_bytes := pg_catalog.uuid_send(pg_catalog.gen_random_uuid());
        SELECT pg_catalog.string_agg(
            pg_catalog.substr('0123456789ABCDEFGHJKMNPQRSTVWXYZ',
                (pg_catalog.get_byte(v_invite_bytes, pos) & 31) + 1, 1),
            '' ORDER BY pos
        )
        INTO v_code
        FROM pg_catalog.unnest(ARRAY[0,1,2,3,4,5,7,9,10,11,12,13]) AS bytes(pos);
        v_code := pg_catalog.substr(v_code, 1, 4) || '-' ||
                  pg_catalog.substr(v_code, 5, 4) || '-' ||
                  pg_catalog.substr(v_code, 9, 4);

        INSERT INTO public.invite_codes (
            code,
            created_by,
            max_uses,
            used_count,
            expires_at,
            request_id,
            assigned_to
        )
        VALUES (
            v_code,
            v_admin_id,
            v_request.requested_quantity,
            0,
            v_expires_at,
            p_request_id,
            v_target_user_id
        )
        ON CONFLICT (code) DO NOTHING
        RETURNING id INTO v_code_id;

        EXIT WHEN FOUND;

    END LOOP;

    -- 11. 更新審核結果

    UPDATE public.invite_code_requests
    SET
        status = 'approved',
        reviewed_by = v_admin_id,
        reviewed_at = clock_timestamp(),
        review_note = v_review_note
    WHERE id = p_request_id;

    -- 12. 保留原有前端回傳格式
    -- 核發及審核稽核由既有觸發器記錄

    RETURN jsonb_build_object(
        'success', true,
        'decision', 'approved',
        'request_id', p_request_id,
        'invite_code_id', v_code_id,
        'code', v_code,
        'max_uses', v_request.requested_quantity,
        'expires_at', v_expires_at
    );

END;
$function$;