/* İç içe pencereler: web'de (react-native-web) her açık pencere Esc'i ayrı dinler; takvim gibi bir iç pencere açıkken Esc alttaki
   alt sayfayı da kapatıp yazılanları kaybettiriyordu. İç pencere açıkken sayıyı artırır; alt sayfa kapanmadan önce sayıya bakar.
   Azaltma bir sonraki turda yapılır: aynı Esc olayını dinleyen alt sayfa hâlâ "açık" görür. */
let open = 0;
export const nestedModalOpen = () => open > 0;
/** İç pencere açıldığında çağır; dönen işlev kapanınca çağrılır. */
export function holdNestedModal(): () => void {
  open += 1;
  return () => { setTimeout(() => { open = Math.max(0, open - 1); }, 0); };
}
