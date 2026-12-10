import React, { useEffect, useState } from 'react';
import { fidApi, ApiRedemption } from '../api/fid';
import { VoucherQr } from './VoucherQr';

/** Cupom de desconto da pesquisa (nota 1-3) enquanto estiver válido e sem uso. */
export const DiscountCoupons: React.FC = () => {
  const [coupons, setCoupons] = useState<ApiRedemption[]>([]);

  useEffect(() => {
    let alive = true;
    let token: string | null = null;
    try {
      token = localStorage.getItem('club-la-ruedita-token-v1');
    } catch {
      /* sem armazenamento: não há conta neste aparelho */
    }
    if (!token) return;
    fidApi
      .me(token)
      .then((me) => {
        if (!alive) return;
        setCoupons(
          me.redemptions.filter(
            (r) => r.reward_id === 'encuesta10' && r.status === 'pendiente' && !!r.expires_at && new Date(r.expires_at) > new Date()
          )
        );
      })
      .catch(() => {});
    return () => {
      alive = false;
    };
  }, []);

  return (
    <>
      {coupons.map((c) => (
        <section key={c.code} className="mb-4 rounded-3xl border-2 border-dashed border-[#4A5D3F] bg-white p-5 text-center">
          <p className="text-xl font-bold text-[#4A5D3F]">{c.name}</p>
          <VoucherQr code={c.code} label={`QR ${c.code}`} />
          <p className="mt-2 text-2xl font-bold tracking-widest">{c.code}</p>
          <p className="mt-1 text-sm">
            Mostralo en la caja. Vale una sola vez, hasta el {new Date(c.expires_at as string).toLocaleDateString('es-AR')}.
          </p>
        </section>
      ))}
    </>
  );
};
