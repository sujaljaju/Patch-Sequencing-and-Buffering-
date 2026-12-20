import csv
import os
import struct
import time
import serial


BAUD_RATE = 921600
CMD_START = 0x53
ACK_READY = 0x52
ACK_BATCH_DONE = 0x12

# The FPGA works on whole patches of 80 words (one 2,560-bit BRAM entry), so a
# transfer is always a multiple of 80 words.
WORDS_PER_PATCH = 80
# Hardware limits on one transfer:
#   * the word count is sent as 16 bits (max 65,535 words),
#   * every patch occupies one BRAM entry, so it cannot exceed the BRAM depth.
# Set BRAM_DEPTH_ENTRIES to the depth you configured in blk_mem_gen_0 (the address is 11 bits wide, so 2048 max).
BRAM_DEPTH_ENTRIES = 1536
MAX_TRANSFER_WORDS = min(65535 // WORDS_PER_PATCH, BRAM_DEPTH_ENTRIES) * WORDS_PER_PATCH

POLL_INTERVAL_SEC = 2

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
CSV_FILE_PATH = os.path.normpath(
    os.path.join(SCRIPT_DIR, "..", "data files", "gca_560_words.csv")
)
POINTER_FILE = os.path.join(SCRIPT_DIR, "pointer.txt")
READBACK_FILE = os.path.join(SCRIPT_DIR, "gca_readback.csv")


def load_csv_values(csv_path):
    """Read every row of the CSV as a 32-bit integer (hex like 0x1A or decimal)."""
    if not os.path.exists(csv_path):
        raise FileNotFoundError(f"CSV file not found: {csv_path}")

    with open(csv_path, "r", newline="") as csv_file:
        rows = [
            row
            for row in csv.reader(csv_file)
            if row and row[0].strip()
        ]

    values = []
    for row_index, row in enumerate(rows):
        value_text = row[0].strip()
        try:
            value = int(value_text, 0)
        except ValueError as error:
            raise ValueError(
                f"Row {row_index}: {value_text!r} is not a valid integer."
            ) from error

        if not 0 <= value <= 0xFFFFFFFF:
            raise ValueError(
                f"Row {row_index}: value {value_text} is outside the 32-bit range."
            )
        values.append(value)
    return values


def compute_max_words_per_batch(total_rows):
    """Largest multiple of 80 that fits in the CSV (and in the hardware limits)."""
    usable = min(total_rows, MAX_TRANSFER_WORDS)
    return (usable // WORDS_PER_PATCH) * WORDS_PER_PATCH


def load_pointer(pointer_file):
    """Return the last saved CSV row index, or zero when no pointer exists."""
    if not os.path.exists(pointer_file):
        return 0

    with open(pointer_file, "r") as pointer:
        lines = [line.strip() for line in pointer if line.strip()]

    if not lines:
        return 0

    try:
        index = int(lines[-1])
    except ValueError as error:
        raise ValueError(f"Invalid row index in pointer file: {pointer_file}") from error

    if index < 0:
        raise ValueError(f"Negative row index in pointer file: {pointer_file}")
    return index


def save_pointer(pointer_file, index):
    with open(pointer_file, "a") as pointer:
        pointer.write(f"{index}\n")


def read_byte(port, description):
    response = port.read(1)
    if len(response) != 1:
        raise TimeoutError(f"Timed out waiting for {description}.")
    return response[0]


def read_exact(port, count, description):
    data = port.read(count)
    if len(data) != count:
        raise TimeoutError(
            f"Timed out waiting for {description} ({len(data)} of {count} bytes received)."
        )
    return data


def save_readback(path, start_index, sent, received):
    """Append sent vs. received words (one line per word) for later inspection."""
    new_file = not os.path.exists(path)
    with open(path, "a", newline="") as handle:
        writer = csv.writer(handle)
        if new_file:
            writer.writerow(["csv_row", "sent", "received", "match"])
        for offset, (tx_value, rx_value) in enumerate(zip(sent, received)):
            writer.writerow([
                start_index + offset,
                f"0x{tx_value:08X}",
                f"0x{rx_value:08X}",
                "OK" if tx_value == rx_value else "MISMATCH",
            ])


def send_one_batch(port):
    all_values = load_csv_values(CSV_FILE_PATH)
    total_rows = len(all_values)
    max_words_per_batch = compute_max_words_per_batch(total_rows)

    start_index = load_pointer(POINTER_FILE)
    available = max(total_rows - start_index, 0)
    batch_words = (min(max_words_per_batch, available) // WORDS_PER_PATCH) * WORDS_PER_PATCH

    if batch_words == 0:
        if available:
            print(
                f"Only {available} unsent row(s) remain; the FPGA needs a multiple of "
                f"{WORDS_PER_PATCH} words, so they are not sent."
            )
        else:
            print(f"No unsent rows remain in {CSV_FILE_PATH}.")
        return False

    end_index = start_index + batch_words
    values = all_values[start_index:end_index]
    patches = batch_words // WORDS_PER_PATCH

    print(
        f"CSV has {total_rows} row(s) -> max words per batch = {max_words_per_batch} "
        f"(multiple of {WORDS_PER_PATCH})."
    )
    print(
        f"Sending {len(values)} value(s) = {patches} patch(es) "
        f"(rows {start_index} through {end_index - 1})."
    )

    port.reset_input_buffer()
    port.write(bytes([CMD_START]))
    port.flush()
    response = read_byte(port, "FPGA start acknowledgment (0x52)")
    if response != ACK_READY:
        raise RuntimeError(
            f"Expected start acknowledgment 0x52; received 0x{response:02X}."
        )
    print("FPGA acknowledged the start byte (0x52).")

    payload = struct.pack(">H", len(values)) + b"".join(
        struct.pack(">I", value) for value in values
    )
    port.write(payload)
    port.flush()
    for index, value in enumerate(values, start=1):
        print(f"[{index:02d}/{len(values):02d}] {value}")

    # The FPGA returns, for every patch, the 80 words its GCA captured.
    received = []
    mismatches = 0
    for patch in range(patches):
        raw = read_exact(port, WORDS_PER_PATCH * 4, f"GCA read-back of patch {patch + 1}/{patches}")
        words = list(struct.unpack(f">{WORDS_PER_PATCH}I", raw))
        sent_patch = values[patch * WORDS_PER_PATCH:(patch + 1) * WORDS_PER_PATCH]
        bad = [
            (patch * WORDS_PER_PATCH + i, s, r)
            for i, (s, r) in enumerate(zip(sent_patch, words))
            if s != r
        ]
        received.extend(words)
        mismatches += len(bad)
        if bad:
            print(f"GCA patch {patch + 1}/{patches}: {len(bad)} MISMATCH(ES)")
            for word_index, s, r in bad[:5]:
                print(f"    word {word_index}: sent 0x{s:08X}, GCA returned 0x{r:08X}")
            if len(bad) > 5:
                print(f"    ... and {len(bad) - 5} more")
        else:
            print(f"GCA patch {patch + 1}/{patches}: all {WORDS_PER_PATCH} words match.")

    response = read_byte(port, "FPGA batch-complete acknowledgment (0x12)")
    if response != ACK_BATCH_DONE:
        raise RuntimeError(
            f"Expected batch-complete acknowledgment 0x12; "
            f"received 0x{response:02X}."
        )

    save_readback(READBACK_FILE, start_index, values, received)
    save_pointer(POINTER_FILE, end_index)
    if mismatches:
        print(f"VERIFICATION FAILED: {mismatches} of {len(values)} words differ (see {READBACK_FILE}).")
    else:
        print(f"VERIFICATION PASSED: all {len(values)} words sent were returned unchanged by the GCA.")
    print(f"FPGA acknowledged the completed batch; next CSV row is {end_index}.")
    return True


def main():
    print("--- FPGA UART Data Sender ---")
    com_port = input("Enter your COM port: ").strip()

    try:
        with serial.Serial(com_port, BAUD_RATE, timeout=5) as port:
            time.sleep(1)
            print(f"Connected at {BAUD_RATE} baud. Press Ctrl+C to stop.")
            while True:
                try:
                    sent = send_one_batch(port)
                    if not sent:
                        print(f"No new CSV data; checking again in {POLL_INTERVAL_SEC}s.")
                        time.sleep(POLL_INTERVAL_SEC)
                except (FileNotFoundError, ValueError) as error:
                    print(f"CSV error: {error}")
                    time.sleep(POLL_INTERVAL_SEC)
                except (TimeoutError, RuntimeError) as error:
                    print(f"UART protocol error: {error}")
                    print("Reset the FPGA before restarting the sender.")
                    break
    except KeyboardInterrupt:
        print("\nStopped by user.")
    except serial.SerialException as error:
        print(f"Serial port error: {error}")
        print("Check the COM port and ensure no other program is using it.")
    finally:
        print("Serial port closed.")


if __name__ == "__main__":
    main()