import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("@/server/payments/asaas-store", () => ({ asaasStore: vi.fn(), restaurantAsaasClient: vi.fn() }));

import { AsaasError } from "@/server/payments/asaas-client";
import { reconcileAsaasInbox } from "@/server/payments/asaas-reconciler";
import { processSubscriptionCancellations, subscriptionPaymentStatus, sweepAsaasSubscriptions } from "@/server/payments/asaas-subscription";

beforeEach(() => vi.spyOn(console, "error").mockImplementation(() => {}));

describe("estorno e contestação da mensalidade", () => {
  it("contestação em qualquer fase conta como estorno (tira o plano)", () => {
    for (const s of ["REFUNDED", "REFUND_IN_PROGRESS", "CHARGEBACK_REQUESTED", "CHARGEBACK_DISPUTE", "AWAITING_CHARGEBACK_REVERSAL"]) {
      expect(subscriptionPaymentStatus(s)).toBe("refunded");
    }
  });
});

function inboxDb(eventType: string, resourceId: string) {
  const rpc = vi.fn().mockResolvedValue({ data: "cancelled", error: null });
  const updates: unknown[] = [];
  const from = (table: string) => {
    const q: Record<string, unknown> = {};
    for (const m of ["select", "eq", "is", "like", "or", "order", "limit"]) q[m] = () => q;
    q.maybeSingle = async () => ({ data: null, error: null });
    q.then = (resolve: (v: unknown) => void) => resolve({ data: table === "asaas_webhook_inbox" ? [{ event_id: "evt-sub", event_type: eventType, account_id: null, resource_id: resourceId }] : [], error: null });
    q.update = (patch: unknown) => { updates.push(patch); return { eq: () => ({ eq: async () => ({ error: null }) }) }; };
    return q;
  };
  return { db: { from, rpc } as never, rpc, updates };
}

describe("assinatura excluída ou inativada no Asaas", () => {
  it("confere no Asaas com a chave do Menzu e encerra o plano", async () => {
    const { db, rpc, updates } = inboxDb("SUBSCRIPTION_DELETED", "sub_1");
    const menzuClient = { getSubscription: vi.fn().mockResolvedValue({ id: "sub_1", status: "INACTIVE", deleted: true }) };
    const summary = await reconcileAsaasInbox({ db, clientFor: async () => null, environment: "sandbox", menzuClient: menzuClient as never });
    expect(menzuClient.getSubscription).toHaveBeenCalledWith("sub_1");
    expect(rpc).toHaveBeenCalledWith("apply_asaas_subscription_ended", { p_provider_subscription_id: "sub_1", p_reason: "asaas_inactive" });
    expect(summary.applied).toBe(1);
    expect(updates).toHaveLength(1);
  });

  it("não confia no corpo do evento: se o Asaas diz que ainda está ativa, nada muda", async () => {
    const { db, rpc, updates } = inboxDb("SUBSCRIPTION_INACTIVATED", "sub_1");
    const menzuClient = { getSubscription: vi.fn().mockResolvedValue({ id: "sub_1", status: "ACTIVE", deleted: false }) };
    const summary = await reconcileAsaasInbox({ db, clientFor: async () => null, environment: "sandbox", menzuClient: menzuClient as never });
    expect(rpc).not.toHaveBeenCalled();
    expect(summary.skipped).toBe(1);
    expect(updates).toHaveLength(1);
  });

  it("assinatura que o Asaas não conhece (404) é descartada; falha temporária fica para depois", async () => {
    const gone = inboxDb("SUBSCRIPTION_DELETED", "sub_x");
    await reconcileAsaasInbox({ db: gone.db, clientFor: async () => null, environment: "sandbox", menzuClient: { getSubscription: vi.fn().mockRejectedValue(new AsaasError("REQUEST_FAILED", 404)) } as never });
    expect(gone.rpc).not.toHaveBeenCalled();
    expect(gone.updates).toHaveLength(1);
    const down = inboxDb("SUBSCRIPTION_DELETED", "sub_x");
    const summary = await reconcileAsaasInbox({ db: down.db, clientFor: async () => null, environment: "sandbox", menzuClient: { getSubscription: vi.fn().mockRejectedValue(new AsaasError("REQUEST_FAILED", 503)) } as never });
    expect(summary.failed).toBe(1);
    expect(down.updates).toHaveLength(0);
  });

  it("o varredor também encerra uma assinatura ativa que o Asaas já excluiu (webhook perdido)", async () => {
    const rpc = vi.fn().mockResolvedValue({ data: "cancelled", error: null });
    const db = { rpc, from: () => ({ select: () => ({ or: () => ({ limit: async () => ({ data: [{ provider: "asaas", provider_subscription_id: "sub_old", pending_provider_subscription_id: null }], error: null }) }) }) }) };
    const client = { listSubscriptionPayments: vi.fn().mockResolvedValue({ data: [] }), getSubscription: vi.fn().mockResolvedValue({ id: "sub_old", status: "ACTIVE", deleted: true }) };
    await sweepAsaasSubscriptions(db as never, client as never);
    expect(rpc).toHaveBeenCalledWith("apply_asaas_subscription_ended", { p_provider_subscription_id: "sub_old", p_reason: "asaas_inactive" });
  });
});

function queueDb(rows: { provider_subscription_id: string; attempts: number; refund_payment_id?: string | null; refunded_at?: string | null }[]) {
  const patches: { patch: Record<string, unknown>; id: unknown }[] = [];
  const db = {
    from: () => ({
      select: () => ({ is: () => ({ lt: () => ({ order: () => ({ limit: async () => ({ data: rows, error: null }) }) }) }) }),
      update: (patch: Record<string, unknown>) => ({ eq: async (_: string, id: unknown) => { patches.push({ patch, id }); return { error: null }; } }),
    }),
  };
  return { db: db as never, patches };
}

describe("cancelamentos pendentes no Asaas", () => {
  it("exclui no Asaas e marca como feito; 404 também conta como feito", async () => {
    const { db, patches } = queueDb([{ provider_subscription_id: "sub_a", attempts: 0 }, { provider_subscription_id: "sub_b", attempts: 2 }]);
    const client = { deleteSubscription: vi.fn().mockResolvedValueOnce({ deleted: true }).mockRejectedValueOnce(new AsaasError("REQUEST_FAILED", 404)) };
    expect(await processSubscriptionCancellations(db, client as never)).toEqual({ done: 2, failed: 0 });
    expect(client.deleteSubscription).toHaveBeenNthCalledWith(1, "sub_a");
    expect(patches.every(({ patch }) => typeof patch.done_at === "string")).toBe(true);
  });

  it("falha temporária: conta a tentativa e tenta de novo depois", async () => {
    const { db, patches } = queueDb([{ provider_subscription_id: "sub_a", attempts: 1 }]);
    const client = { deleteSubscription: vi.fn().mockRejectedValue(new AsaasError("REQUEST_FAILED", 503)) };
    expect(await processSubscriptionCancellations(db, client as never)).toEqual({ done: 0, failed: 1 });
    expect(patches[0]!.patch).toMatchObject({ attempts: 2, last_error: "REQUEST_FAILED:503" });
    expect(patches[0]!.patch.done_at).toBeUndefined();
  });

  it("cancelamento em até 7 dias: reembolsa a cobrança antes de excluir a assinatura", async () => {
    const { db, patches } = queueDb([{ provider_subscription_id: "sub_a", attempts: 0, refund_payment_id: "pay_9", refunded_at: null }]);
    const client = { refundPayment: vi.fn().mockResolvedValue({ id: "pay_9", status: "REFUNDED" }), deleteSubscription: vi.fn().mockResolvedValue({ deleted: true }) };
    expect(await processSubscriptionCancellations(db, client as never)).toEqual({ done: 1, failed: 0 });
    expect(client.refundPayment).toHaveBeenCalledWith("pay_9");
    expect(patches[0]!.patch).toMatchObject({ refunded_at: expect.any(String), done_at: expect.any(String) });
  });

  it("reembolso que falha não marca nada como feito (o dinheiro precisa voltar)", async () => {
    const { db, patches } = queueDb([{ provider_subscription_id: "sub_a", attempts: 0, refund_payment_id: "pay_9", refunded_at: null }]);
    const client = { refundPayment: vi.fn().mockRejectedValue(new AsaasError("REQUEST_FAILED", 400)), deleteSubscription: vi.fn() };
    expect(await processSubscriptionCancellations(db, client as never)).toEqual({ done: 0, failed: 1 });
    expect(client.deleteSubscription).not.toHaveBeenCalled();
    expect(patches[0]!.patch).toMatchObject({ attempts: 1, last_error: "REQUEST_FAILED:400" });
    expect(patches[0]!.patch.refunded_at).toBeUndefined();
  });

  it("não faz nada sem a chave do Menzu", async () => {
    expect(await processSubscriptionCancellations({} as never, null)).toEqual({ done: 0, failed: 0 });
  });
});
