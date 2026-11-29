export type PaymentSetupAwareness = { title: string; message: string }

/** User-facing explanations for trusted server-side Paystack rejection codes. */
export function getPaymentSetupAwareness(errorCode: string | null | undefined): PaymentSetupAwareness | null {
  switch (errorCode) {
    case 'PAYSTACK_CREDENTIALS_REJECTED':
      return {
        title: 'Online checkout needs attention',
        message: 'Paystack did not authorize this checkout request. This can be caused by the payment account status or API permissions; it does not by itself prove that a key is incorrect. No payment has been verified and no ticket has been issued. Please contact NODARA support before repeatedly retrying.',
      }
    case 'PAYSTACK_CURRENCY_UNAVAILABLE':
      return {
        title: 'This ticket currency is unavailable',
        message: 'Paystack could not accept the event currency for this account. No payment has been verified and no ticket has been issued. Please contact NODARA support.',
      }
    case 'PAYSTACK_AMOUNT_REJECTED':
      return {
        title: 'This ticket amount was rejected',
        message: 'Paystack rejected the amount for this checkout. No payment has been verified and no ticket has been issued. Please contact NODARA support.',
      }
    case 'PAYSTACK_INIT_REJECTED':
      return {
        title: 'Secure checkout could not start',
        message: 'The payment provider did not accept the checkout request. No payment has been verified and no ticket has been issued. Please contact NODARA support before retrying.',
      }
    default:
      return null
  }
}
