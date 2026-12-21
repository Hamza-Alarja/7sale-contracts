// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title SevenSaleCurveMath
/// @notice Pure math helpers for the 7sale linear bonding curve.
/// This contract implements precise integer arithmetic (no floating point)
/// and exposes P0, m, priceAtSupply, costBetweenSupplyPoints helpers.
library SevenSaleCurveMath {
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    // Token counts (whole tokens, not atoms)
    uint256 internal constant Q_TOKENS = 600_000_000; // curve allocation
    uint256 internal constant L_TOKENS = 400_000_000; // graduation liquidity tokens

    // Token decimals (atoms per whole token)
    // Units:
    // - q (supply) is commonly passed in atoms (1 token = T_DECIMALS atoms)
    // - P(q) we represent as wei per WHOLE token (not per atom) to avoid sub-wei prices
    // - P0() returns wei per token
    // - m() returns wei per token^2
    // - costBetweenSupplyPoints takes q in atoms and returns wei
    uint256 internal constant T_DECIMALS = 1e18;

    // Graduation target in wei (10 BNB)
    uint256 internal constant R_WEI = 10 * 1e18;

    /// @dev Full-precision mulDiv from OpenZeppelin (returns floor(a*b/denominator))
    function mulDiv(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256 result) {
        unchecked {
            // 512-bit multiply [prod1 prod0] = a * b
            uint256 prod0; // least significant 256
            uint256 prod1; // most significant 256
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }

            if (prod1 == 0) {
                return prod0 / denominator;
            }

            require(denominator > prod1, "mulDiv overflow");

            // Make division exact by subtracting remainder from [prod1 prod0]
            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, denominator)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }

            // Factor powers of two out of denominator
            uint256 twos = denominator & (~denominator + 1);
            assembly {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }

            prod0 |= prod1 * twos;

            // Compute inverse of denominator mod 2^256
            uint256 inv = (3 * denominator) ^ 2;
            inv *= 2 - denominator * inv; // inverse mod 2^8
            inv *= 2 - denominator * inv; // inverse mod 2^16
            inv *= 2 - denominator * inv; // inverse mod 2^32
            inv *= 2 - denominator * inv; // inverse mod 2^64
            inv *= 2 - denominator * inv; // inverse mod 2^128
            inv *= 2 - denominator * inv; // inverse mod 2^256

            result = prod0 * inv;
            return result;
        }
    }

    /// @notice Returns P0 (wei per WHOLE token) as integer.
    /// Units: wei / token
    /// Formula (derived): P0_token = R/L - m_token * Q
    function P0() internal pure returns (uint256) {
        uint256 q = Q_TOKENS; // whole tokens
        uint256 l = L_TOKENS;
        // compute m_token first
        uint256 mToken = m();
        // R/L is wei per token
        uint256 R_div_L = mulDiv(R_WEI, 1, l);
        // mToken * Q may be large: compute with mulDiv
        uint256 mQ = mulDiv(mToken, q, 1);
        require(R_div_L >= mQ, "P0 underflow");
        return R_div_L - mQ;
    }

    /// @notice Returns slope m (wei per token^2) as integer.
    /// Units: wei / token^2
    /// Formula (derived): m_token = 2*R*(Q - L) / (L * Q^2)
    function m() internal pure returns (uint256) {
        uint256 q = Q_TOKENS;
        uint256 l = L_TOKENS;
        // numerator = 2 * R * (Q - L)
        uint256 numer = 2 * R_WEI * (q - l);
        // denom = L * Q^2
        uint256 denom = l * q * q;
        return mulDiv(numer, 1, denom);
    }

    /// @notice Marginal price at given number of curve tokens sold (input in atoms).
    /// Returns wei per WHOLE token (units: wei / token). Rounds down.
    /// Use this value together with token quantities (atoms) converted by dividing by T_DECIMALS.
    function priceAtSupply(uint256 tokensSoldAtoms) internal pure returns (uint256) {
        require(tokensSoldAtoms <= Q_TOKENS * T_DECIMALS, "tokensSold > curve supply");
        // Compute p(q) directly from R and m rational form to avoid intermediate truncation:
        // p(q) = R/L + m * (q_tokens - Q)
        // where m = 2*R*(Q-L) / (L*Q^2)
        uint256 R_div_L = mulDiv(R_WEI, 1, L_TOKENS);
        uint256 Qatoms = Q_TOKENS * T_DECIMALS;
        uint256 m_numer = 2 * R_WEI * (Q_TOKENS - L_TOKENS);
        uint256 m_denom = L_TOKENS * Q_TOKENS * Q_TOKENS;
        if (tokensSoldAtoms >= Qatoms) {
            uint256 diff = tokensSoldAtoms - Qatoms;
            uint256 add = mulDiv(m_numer, diff, m_denom * T_DECIMALS);
            return R_div_L + add;
        } else {
            uint256 diff = Qatoms - tokensSoldAtoms;
            uint256 sub = mulDiv(m_numer, diff, m_denom * T_DECIMALS);
            // ensure no underflow
            if (R_div_L >= sub) return R_div_L - sub;
            return 0;
        }
    }

    /// @notice Exact integral (wei) between two supply points expressed in atoms. Rounds down.
    /// cost = P0 * Δ_tokens + 0.5 * m * (q1_tokens^2 - q0_tokens^2)
    function costBetweenSupplyPoints(uint256 q0Atoms, uint256 q1Atoms) internal pure returns (uint256) {
        require(q1Atoms >= q0Atoms, "q1 < q0");
        // Canonical, path-independent implementation:
        // costBetweenSupplyPoints(a,b) = cumulativeCost(b) - cumulativeCost(a)
        return cumulativeCost(q1Atoms) - cumulativeCost(q0Atoms);
    }

    /// @notice Canonical cumulative cost function C(q) = floor(N(q)/D) implemented
    /// using gcd reduction to keep all intermediate uint256-safe.
    /// Uses the derivation in the audit notes: C(q) = Aq - Bq - (Ar*D2_REDUCED < Br ? 1 : 0)
    function cumulativeCost(uint256 qAtoms) internal pure returns (uint256) {
        require(qAtoms <= Q_TOKENS * T_DECIMALS, "q > curve supply");

        uint256 g = _computeG(qAtoms);

        (uint256 Aq, uint256 Ar) = _linearQuotientAndRemainder(qAtoms);
        (uint256 Bq, uint256 Br) = _curveQuotientAndRemainder(g);

        uint256 result;
        if (Aq > Bq) {
            result = Aq - Bq;
        } else {
            return 0;
        }

        if (_needsFractionBorrow(Ar, Br)) {
            require(result > 0, "cumulative underflow");
            result -= 1;
        }

        return result;
    }

    function _computeG(uint256 qAtoms) internal pure returns (uint256) {
        uint256 Q = Q_TOKENS;
        uint256 T = T_DECIMALS;
        uint256 twoQTimesT = 2 * Q * T;
        return qAtoms * (twoQTimesT - qAtoms);
    }

    function _linearQuotientAndRemainder(uint256 qAtoms) internal pure returns (uint256 Aq, uint256 Ar) {
        uint256 L = L_TOKENS;
        uint256 T = T_DECIMALS;
        uint256 D1 = L * T;
        Aq = mulDiv(R_WEI, qAtoms, D1);
        Ar = mulmod(R_WEI, qAtoms, D1);
    }

    function _curveQuotientAndRemainder(uint256 g) internal pure returns (uint256 Bq, uint256 Br) {
        uint256 Q = Q_TOKENS;
        uint256 L = L_TOKENS;
        uint256 T = T_DECIMALS;
        uint256 m_numer = 2 * R_WEI * (Q - L);
        uint256 m_denom = L * Q * Q;
        uint256 D2 = m_denom * 2 * (T * T);
        Bq = mulDiv(m_numer, g, D2);
        Br = mulmod(m_numer, g, D2);
    }

    function _needsFractionBorrow(uint256 Ar, uint256 Br) internal pure returns (bool) {
        uint256 Q = Q_TOKENS;
        uint256 T = T_DECIMALS;
        uint256 D2_REDUCED = 2 * Q * Q * T;
        uint256 left = Ar * D2_REDUCED;
        return left < Br;
    }
}
