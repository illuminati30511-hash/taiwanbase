-- Member-requested codes retain a 10-use limit at the table boundary.
alter table public.invite_codes
  drop constraint invite_codes_max_uses_check,
  add constraint invite_codes_max_uses_check check (
    max_uses between 1 and case when request_id is null then 50 else 10 end
  );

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
       OR p_max_uses NOT BETWEEN 1 AND 50
    THEN

        RAISE EXCEPTION
            '邀請人數必須介於1至50';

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

    IF p_max_uses > 10 AND public.is_founder() IS DISTINCT FROM true THEN
        RAISE EXCEPTION '僅最高管理員可以核發超過10次的邀請碼'
            USING ERRCODE = '42501';
    END IF;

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
        FROM pg_catalog.unnest(ARRAY[0,1,2,3,4,5,7]) AS bytes(pos);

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
