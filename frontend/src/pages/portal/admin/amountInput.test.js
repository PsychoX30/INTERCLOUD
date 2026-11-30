import { parseAmount, amountFieldValue, sumItems, itemsPayload, formatIDR } from "./amountInput";

describe("amountInput — a deduction has to keep its minus", () => {
  test("a lone minus is not destroyed (the regression that blocked kasbon)", () => {
    // Before the fix the field was <input type="number"> backed by
    // Number(e.target.value), so "-" became NaN -> React wrote 0 back and the
    // user ended up with a positive number.
    expect(amountFieldValue("-")).toBe("-");
    expect(parseAmount("-")).toBe(0);
    expect(parseAmount("")).toBe(0);
  });

  test("negative amounts parse as negative", () => {
    expect(parseAmount("-500000")).toBe(-500000);
    expect(parseAmount("-1.500.000")).toBe(-1500000);
    expect(parseAmount("Rp -250000")).toBe(-250000);
  });

  test("positive and id-ID grouped amounts still parse", () => {
    expect(parseAmount("5000000")).toBe(5000000);
    expect(parseAmount("5.000.000")).toBe(5000000);
    expect(parseAmount("Rp 1.500.000")).toBe(1500000);
  });

  test("garbage and NaN never leak into a payload", () => {
    expect(parseAmount("abc")).toBe(0);
    expect(parseAmount(NaN)).toBe(0);
    expect(parseAmount(Infinity)).toBe(0);
    expect(parseAmount(null)).toBe(0);
    expect(parseAmount(undefined)).toBe(0);
  });

  test("sumItems reproduces the backend sum, deduction included", () => {
    // Mirrors test_salary_amount_computed_with_negative_component in the backend.
    const items = [
      { description: "Gaji pokok", amount: "5000000" },
      { description: "Tunjangan", amount: "500000" },
      { description: "Potongan kasbon", amount: "-150000" },
    ];
    expect(sumItems(items)).toBe(5350000);
  });

  test("a deduction larger than the salary yields a negative total", () => {
    expect(sumItems([{ amount: "1000000" }, { amount: "-1500000" }])).toBe(-500000);
  });

  test("itemsPayload converts text amounts to numbers and keeps the sign", () => {
    const payload = itemsPayload([
      { description: " Gaji pokok ", amount: "5000000" },
      { description: "Potongan hutang", amount: "-500000" },
      { description: "", amount: "" }, // blank row dropped
    ]);
    expect(payload).toEqual([
      { description: "Gaji pokok", amount: 5000000 },
      { description: "Potongan hutang", amount: -500000 },
    ]);
  });

  test("formatIDR puts the minus in front of Rp", () => {
    expect(formatIDR(-500000).replace(/\u00a0/g, " ")).toBe("-Rp 500.000");
    expect(formatIDR(500000).replace(/\u00a0/g, " ")).toBe("Rp 500.000");
    expect(formatIDR(0).replace(/\u00a0/g, " ")).toBe("Rp 0");
  });
});