--1) Passenger Booking and Payment Summary
-- User Defined Function
CREATE OR ALTER FUNCTION dbo.fn_GetPassengerTotalPayments (@PassengerID INT)
RETURNS DECIMAL(12, 2)
AS
BEGIN
    DECLARE @TotalAmount DECIMAL(12, 2);

    SELECT @TotalAmount = ISNULL(SUM(py.amount), 0.00)
    FROM Booking_Passengers bp
    INNER JOIN Payments py ON bp.booking_id = py.booking_id
    WHERE bp.passenger_id = @PassengerID
      AND py.payment_status = 'SUCCESS';

    RETURN @TotalAmount;
END;
GO
CREATE PROCEDURE SP_GETPASSENGER_BOOKING_DETAILS 
@Passenger_ID INT
AS
BEGIN
	WITH passenger_booking_CTE 
	AS
	(
		SELECT CONCAT(P.first_name,' ',P.last_name) AS Passenger_Name,
				B.booking_id, B.booking_date, B.booking_status,
				F.flight_number,
				T.ticket_number,
				ISNULL(Py.payment_status, 'NO PAYMENT') AS payment_status
				FROM Passengers AS P 
				INNER JOIN Booking_Passengers AS BP ON P.passenger_id = BP.passenger_id
				INNER JOIN Bookings AS B ON B.booking_id = BP.booking_id
				INNER JOIN Tickets AS T ON T.booking_passenger_id = BP.booking_passenger_id
				INNER JOIN Flight_Schedules AS FS ON T.flight_schedule_id = FS.flight_schedule_id
				INNER JOIN Flights AS F ON F.flight_id = FS.flight_id
				LEFT JOIN Payments AS Py ON Py.booking_id = b.booking_id -- if passenger creates booking but payment could be pending or missing
				WHERE P.passenger_id = @Passenger_ID
	)
	SELECT 
        Passenger_Name,
        booking_id,
        booking_date,
        booking_status,
        flight_number,
        ticket_number,
        payment_status,
        dbo.fn_GetPassengerTotalPayments(@Passenger_ID) AS Total_Amount  -- user defined function call 
    FROM passenger_booking_CTE;
END;
EXEC SP_GETPASSENGER_BOOKING_DETAILS @Passenger_Id = 6


--2) Flight Seat Allocation
CREATE OR ALTER FUNCTION dbo.fn_ValidateSeatForFlight 
(
    @FlightScheduleID INT,
    @SeatID INT
)
RETURNS INT -- Returns 1 if valid, 0 if invalid
AS
BEGIN
    DECLARE @IsValid INT = 0;

    IF EXISTS (  -- whether the given seat is available in the flight or not 
        SELECT 1
        FROM Flight_Schedules fs
        INNER JOIN Aircraft_Seats ast ON fs.aircraft_id = ast.aircraft_id
        WHERE fs.flight_schedule_id = @FlightScheduleID
          AND ast.seat_id = @SeatID
    )
    BEGIN
        SET @IsValid = 1;
    END

    RETURN @IsValid;
END;
GO

CREATE OR ALTER TRIGGER trg_PreventDuplicateSeatAllocation
ON Ticket_Seats
INSTEAD OF INSERT
AS
BEGIN
    SET NOCOUNT ON;

    -- Check if any of the seats being inserted are already taken on that flight schedule
    IF EXISTS (
        SELECT 1 
        FROM inserted i
        INNER JOIN Ticket_Seats ts ON i.flight_schedule_id = ts.flight_schedule_id 
                                  AND i.seat_id = ts.seat_id
    )
    BEGIN -- if the seat aleardy exists on the flight then it should raise an error
        RAISERROR('Error: This seat is already booked/assigned for this flight schedule!', 16, 1);
        ROLLBACK TRANSACTION; -- if a duplicate seat is detected transaction is cancelled rather than not allowing an invalid seat allocation
        RETURN;
    END

    INSERT INTO Ticket_Seats (ticket_id, flight_schedule_id, seat_id)
    SELECT ticket_id, flight_schedule_id, seat_id
    FROM inserted;
END;
GO


CREATE OR ALTER PROCEDURE sp_AssignFlightSeat
    @TicketID INT,
    @FlightScheduleID INT,
    @SeatID INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        WITH TicketSchedule_CTE AS (
            SELECT 
                t.ticket_id,
                fs.flight_schedule_id,
                fs.aircraft_id
            FROM Tickets t
            INNER JOIN Flight_Schedules fs ON t.flight_schedule_id = fs.flight_schedule_id
            WHERE t.ticket_id = @TicketID
              AND fs.flight_schedule_id = @FlightScheduleID
        )
        SELECT TOP 1 * FROM TicketSchedule_CTE; -- This retrieves the matching record

        IF @@ROWCOUNT = 0 -- if the ticket and flight schedule is invalid the SELECT returns 0 rows so the main reason behind putting @@ROWCOUNT = 0
        BEGIN
            RAISERROR('Invalid Ticket ID or Flight Schedule ID provided.', 16, 1);
            RETURN;
        END

        IF dbo.fn_ValidateSeatForFlight(@FlightScheduleID, @SeatID) = 0
        BEGIN
            RAISERROR('Invalid Seat: The requested seat does not belong to the aircraft assigned to this flight schedule.', 16, 1);
            RETURN;
        END

        INSERT INTO Ticket_Seats (ticket_id, flight_schedule_id, seat_id)
        VALUES (@TicketID, @FlightScheduleID, @SeatID);

        PRINT 'Seat successfully assigned!';

    END TRY
    BEGIN CATCH
        DECLARE @ErrorMessage NVARCHAR(4000) = ERROR_MESSAGE();
        RAISERROR(@ErrorMessage, 16, 1);
    END CATCH
END;
GO	

EXEC sp_AssignFlightSeat
    @TicketID = 11,
    @FlightScheduleID = 11,
    @SeatID = 15;

-- 3) Cancel a booking
CREATE OR ALTER PROCEDURE sp_cancel_booking
    @BookingID INT
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (
        SELECT 1
        FROM Bookings
        WHERE booking_id = @BookingID
    )
    BEGIN
        PRINT 'Booking Does Not Exist';
        RETURN;
    END;
    IF NOT EXISTS (
        SELECT 1
        FROM Bookings
        WHERE booking_id = @BookingID
          AND booking_status = 'CONFIRMED'
    )
    BEGIN
        PRINT 'Booking is not confirmed';
        RETURN;
    END;
-- Update booking status
UPDATE Bookings
SET booking_status = 'CANCELLED'
WHERE booking_id = @BookingID;

-- Display updated booking details
SELECT
    b.booking_id,
    CONCAT(p.first_name, ' ', p.last_name) AS passenger_name,
    t.ticket_number,
    b.booking_status AS UpdatedBookingStatus
FROM Bookings b
INNER JOIN Booking_Passengers bp
    ON b.booking_id = bp.booking_id
INNER JOIN Passengers p
    ON p.passenger_id = bp.passenger_id
INNER JOIN Tickets t
    ON bp.booking_passenger_id = t.booking_passenger_id
WHERE b.booking_id = @BookingID;
END;
GO
EXEC sp_cancel_booking @BookingID = 48;



--4) Rank Passengers based on their bookings
CREATE PROCEDURE sp_RankPassengersbybookings
@BookingStatus NVARCHAR(50)
AS
BEGIN
    With Passenger_CTE AS
    (
    SELECT P.passenger_id AS Passenger_id,
    CONCAT(P.first_name, ' ', P.last_name) AS passenger_name,
    COUNT(B.booking_id) AS Total_Bookings,
    DENSE_RANK() OVER (ORDER BY COUNT(B.booking_id) DESC) AS Passenger_rank
    FROM Passengers P 
    INNER JOIN Booking_Passengers BP ON P.passenger_id = BP.passenger_id
    INNER JOIN Bookings B ON B.booking_id = BP.booking_id
    WHERE B.booking_status = @BookingStatus
    GROUP BY 
    P.passenger_id, 
    P.first_name, 
    P.last_name
    )

SELECT 
Passenger_id,
passenger_name,
Total_Bookings,
Passenger_rank
FROM Passenger_CTE
ORDER BY Passenger_rank, Passenger_id
END;
EXEC sp_RankPassengersbybookings @BookingStatus = 'CONFIRMED';


--5) Rank flights based on their bookings
CREATE OR ALTER PROCEDURE sp_RankFightsbyBooking
@StartDate DATE,
@endDate DATE
AS
BEGIN 
    With flight_CTE AS
    (
    SELECT 
    fs.flight_schedule_id AS Flight_schedule_id,
    f.flight_number AS Flight_number,
    fs.departure_datetime AS DepartureDate,
    COUNT(T.ticket_id) AS Total_tickets
    FROM Flight_Schedules fs
    INNER JOIN Flights f ON f.flight_id = fs.flight_id
    LEFT JOIN Tickets t ON fs.flight_schedule_id = t.flight_schedule_id
    WHERE CAST(fs.departure_datetime AS DATE) BETWEEN @StartDate AND @EndDate
    GROUP BY 
    fs.flight_schedule_id, f.flight_number, fs.departure_datetime
    )
SELECT
Flight_schedule_id,
Flight_number,
DepartureDate,
Total_tickets,
RANK() OVER (ORDER BY total_tickets DESC) AS flight_booking_rank,
SUM(Total_tickets) OVER() AS Overall_ticket_count,
ROW_NUMBER() OVER (ORDER BY DepartureDate ASC) AS sequential_row_number
FROM flight_CTE;
END;
EXEC sp_RankFightsbyBooking 
    @StartDate = '2026-12-01', 
    @EndDate = '2026-12-31';



--6) Calculate Passenger Spending which is successful
CREATE OR ALTER FUNCTION dbo.fn_GetPassengerTotalSpending (@PassengerID INT)
RETURNS DECIMAL (12,2)
AS 
BEGIN
DECLARE @TotalSpent DECIMAL(12,2);

    SELECT @TotalSpent = ISNULL(SUM(p.amount), 0.00)
    FROM Passengers ps
    INNER JOIN Booking_Passengers bp ON ps.passenger_id = bp.passenger_id
    INNER JOIN Bookings b ON bp.booking_id = b.booking_id
    INNER JOIN Payments p ON b.booking_id = p.booking_id
    WHERE ps.passenger_id = @PassengerID
      AND p.payment_status = 'SUCCESS'; 
    RETURN @TotalSpent;
END;
GO
CREATE OR ALTER PROCEDURE SP_GetPassengerSpending
@PassengerID INT
AS
BEGIN
    With PassengerBooking_CTE AS
    (
    SELECT p.passenger_id AS PassengerID,
    CONCAT(p.first_name,' ',p.last_name) AS PassengerName,
    b.booking_id,
    t.ticket_id
    FROM Passengers p
    LEFT JOIN Booking_Passengers bp ON p.passenger_id = bp.passenger_id -- passengers include even if they havent made any booking
    LEFT JOIN Bookings b ON bp.booking_id = b.booking_id --Existing passenger records are preserved even if there is no matching booking
    LEFT JOIN Tickets t ON bp.booking_passenger_id = t.booking_passenger_id -- Passengers without tickets are still retained in the result.
    WHERE p.passenger_id = @PassengerID
    )
SELECT 
        PassengerID,
        PassengerName,
        COUNT(DISTINCT booking_id) AS Total_bookings,
        COUNT(DISTINCT ticket_id) AS Total_tickets,
        dbo.fn_GetPassengerTotalSpending(@PassengerID) AS Total_successful_spending
    FROM PassengerBooking_CTE
    GROUP BY 
        PassengerID,
        PassengerName;
END;
GO   
EXEC SP_GetPassengerSpending @PassengerID = 7



CREATE TABLE Booking_Status_History (
    history_id INT IDENTITY(1,1) PRIMARY KEY,
    booking_id INT,
    old_status NVARCHAR(50),
    new_status NVARCHAR(50),
    changed_date DATETIME DEFAULT GETDATE()
);
GO
--7)Automatically Update Booking Status (changing the passenger bookingstatus)
CREATE OR ALTER Trigger trg_booking_update 
ON Bookings
AFTER UPDATE 
AS
BEGIN
    SET NOCOUNT ON;
    INSERT INTO Booking_Status_History(booking_id, old_status, new_status, changed_date)
    SELECT
    d.booking_id,
    d.booking_status AS old_status,
    i.booking_status AS new_status,
    GETDATE() AS changed_date
    FROM deleted d
    JOIN inserted i ON d.booking_id = i.booking_id
    WHERE ISNULL(d.booking_status, '') <> ISNULL(i.booking_status, '');
END;
GO

CREATE OR ALTER PROCEDURE sp_update_booking_status
@BookingID INT,
@NewStatus NVARCHAR(50)
AS
BEGIN
IF NOT EXISTS (SELECT 1 FROM Bookings WHERE booking_id = @BookingID)
    BEGIN
        RAISERROR('Booking ID does not exist.', 16, 1);
        RETURN;
    END;

    WITH bookingupdate_CTE AS
    (
    SELECT 
    B.booking_id AS bookingId,
    B.booking_date AS bookingdate,
    B.booking_status AS bookingstatus,
    T.ticket_id AS ticketID,
    T.booking_passenger_id AS bookingpassengerid,
    T.flight_schedule_id AS flightscheduleid,
    T.ticket_number AS ticketnumber,
    T.ticket_status,
    T.issue_date
    FROM Bookings B 
    INNER JOIN Booking_Passengers BP ON B.booking_id = BP.booking_id
    INNER JOIN Tickets T ON BP.booking_passenger_id = T.booking_passenger_id
    WHERE b.booking_id = @BookingID
    )
SELECT * FROM bookingupdate_CTE;
UPDATE Bookings
    SET booking_status = @NewStatus
    WHERE booking_id = @BookingID;
END;
EXEC sp_update_booking_status 
    @BookingID = 2,              
    @NewStatus = 'CONFIRMED';

SELECT * FROM Booking_Status_History;
        
--7)Validate seat allocation and assign a seat
CREATE OR ALTER FUNCTION dbo.fn_IsSeatAvailable
(
@FlightScheduleID INT,
@SeatID INT
)
RETURNS BIT -- numeric type to store 0 or 1 or null
AS
BEGIN 
    DECLARE @IsAvailable BIT
    IF EXISTS ( SELECT 1 FROM Ticket_Seats WHERE flight_schedule_id = @FlightScheduleID and seat_id = @SeatID)  -- checks whether seat aleardy exists
    BEGIN 
        SET @IsAvailable = 0 -- if exists seat is not available
    END
    ELSE
    BEGIN
        SET @IsAvailable = 1
    END
    RETURN @IsAvailable;
END;

CREATE TABLE Seat_Assignment_History (
    history_id INT IDENTITY(1,1) PRIMARY KEY,
    ticket_id INT,
    flight_schedule_id INT,
    seat_id INT,
    assigned_date DATE 
);
GO
CREATE OR ALTER TRIGGER TRG_TicketSeat 
ON Ticket_Seats
AFTER INSERT 
AS
BEGIN 
    SET NOCOUNT ON;
    INSERT INTO Seat_Assignment_History(ticket_id, flight_schedule_id, seat_id, assigned_date)
    SELECT 
    ticket_id,
    flight_schedule_id,
    seat_id,
    GETDATE() AS assigned_date 
    FROM inserted
END;
GO 

CREATE OR ALTER PROCEDURE sp_AssignSeat_to_ticket
(
    @TicketID INT,
    @FlightScheduleID INT,
    @SeatID INT
)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @AircraftID INT;
    DECLARE @TicketStatus VARCHAR(20);

    -- Step 1: Retrieve details using CTE
    ;WITH flight_ticket_CTE AS
    (
        SELECT
            T.ticket_id,
            T.flight_schedule_id,
            T.ticket_status,
            T.issue_date,
            FS.aircraft_id,
            FS.schedule_status,
            FS.departure_datetime,
            FS.arrival_datetime
        FROM Tickets T
        INNER JOIN Flight_Schedules FS
            ON T.flight_schedule_id = FS.flight_schedule_id
        WHERE T.ticket_id = @TicketID
          AND FS.flight_schedule_id = @FlightScheduleID
    )
    SELECT
        @AircraftID = aircraft_id,
        @TicketStatus = ticket_status
    FROM flight_ticket_CTE;

    -- Step 2: Check whether ticket and schedule exist
    IF @AircraftID IS NULL
    BEGIN
        THROW 50001, 'Invalid ticket or flight schedule.', 1;
    END;

    -- Step 3: Check ticket status
    IF @TicketStatus <> 'CONFIRMED'
    BEGIN
        THROW 50002, 'Ticket is not confirmed.', 1;
    END;

    -- Step 4: Validate seat belongs to aircraft
    IF NOT EXISTS
    (
        SELECT 1
        FROM Aircraft_Seats
        WHERE aircraft_id = @AircraftID
          AND seat_id = @SeatID
    )
    BEGIN
        THROW 50003, 'Invalid seat for this aircraft.', 1;
    END;

    -- Step 5: Check seat availability using function
    IF dbo.fn_IsSeatAvailable(@FlightScheduleID, @SeatID) = 0
    BEGIN
        THROW 50004, 'This seat is already occupied.', 1;
    END;

    -- Step 6: Assign seat
    INSERT INTO Ticket_Seats
    (
        ticket_id,
        flight_schedule_id,
        seat_id
    )
    VALUES
    (
        @TicketID,
        @FlightScheduleID,
        @SeatID
    );

    PRINT 'Seat assigned successfully.';

END;
GO

SELECT * FROM Tickets;
SELECT * FROM Flight_Schedules;
SELECT * FROM Aircraft_Seats;
SELECT * FROM Ticket_Seats;

EXEC sp_AssignSeat_to_ticket
    @TicketID = 1,
    @FlightScheduleID = 1,
    @SeatID = 1;


--9) Passenger Booking and Flight Seat allocation
CREATE OR ALTER FUNCTION dbo.fn_GetPassengerTotalPayments
(
@PassengerID INT
)
RETURNS DECIMAL(12,2)
AS
BEGIN
    DECLARE @TotalAmount DECIMAL(12,2)
    SELECT @TotalAmount = ISNULL(SUM(PY.amount),0.00)
    FROM Booking_Passengers BP
    INNER JOIN Payments PY
        ON BP.booking_id = PY.booking_id
    WHERE BP.passenger_id = @PassengerID
      AND PY.payment_status = 'SUCCESS';
    RETURN @TotalAmount;
END;
GO
CREATE OR ALTER FUNCTION dbo.fn_ValidateSeatForFlight
(
    @FlightScheduleID INT,
    @SeatID INT
)
RETURNS INT
AS
BEGIN
    DECLARE @IsValid INT = 0;
    IF EXISTS
    (
        SELECT 1
        FROM Flight_Schedules FS
        INNER JOIN Aircraft_Seats AST
            ON FS.aircraft_id = AST.aircraft_id
        WHERE FS.flight_schedule_id = @FlightScheduleID
          AND AST.seat_id = @SeatID
    )
    BEGIN
        SET @IsValid = 1;
    END;
    RETURN @IsValid;
END;
GO

CREATE OR ALTER TRIGGER dbo.trg_PreventDuplicateSeatAllocation  -- To prevent duplicate seat allocation 
ON dbo.Ticket_Seats
INSTEAD OF INSERT
AS
BEGIN
    SET NOCOUNT ON;
    -- 1. Check duplicates against existing records
    IF EXISTS
    (
        SELECT 1
        FROM inserted I
        INNER JOIN dbo.Ticket_Seats TS
            ON I.flight_schedule_id = TS.flight_schedule_id 
           AND I.seat_id = TS.seat_id    -- checks whether same seat is allocated to the same flight schedule
    )
    BEGIN
        THROW 50001, 'Seat is already booked', 1;
    END;
    -- 2. Check duplicates within the same INSERT statement
    IF EXISTS  -- Prevents two passengers from recieving the same seat on the same flight 
    (
        SELECT flight_schedule_id, seat_id
        FROM inserted
        GROUP BY flight_schedule_id, seat_id
        HAVING COUNT(*) > 1  --catches duplicates within a batch of multiple inserted records 
    )
    BEGIN
        THROW 50001, 'Seat is already booked', 1;
    END;
     -- 3. Validate whether the seat belongs to the flight aircraft
    IF EXISTS
    (
        SELECT 1
        FROM inserted I
        WHERE dbo.fn_ValidateSeatForFlight(
            I.flight_schedule_id,
            I.seat_id
        ) = 0  -- Look through the inserted rows and tell me if any of them returns a 0 and if finds one row then condition evaluates True
    )
    BEGIN
        THROW 50002, 'Invalid seat for this flight', 1;
    END;
    INSERT INTO dbo.Ticket_Seats
    (
        ticket_id,
        flight_schedule_id,
        seat_id
    )
    SELECT
        ticket_id,
        flight_schedule_id,
        seat_id
    FROM inserted;
END;
GO


CREATE UNIQUE INDEX UQ_TicketSeats_Flight_Seat -- To handle duplicates like preventing the same seat from being assigned to two different tickets on same flight schedule
ON Ticket_Seats (flight_schedule_id, seat_id);
GO


CREATE OR ALTER PROCEDURE sp_PassengerBookingAndSeatAllocation
(
    @PassengerID INT,
    @TicketID INT,
    @FlightScheduleID INT,
    @SeatID INT
)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Message NVARCHAR(200);
    IF NOT EXISTS  -- checking whether the passenger actually owns the ticket they are trying to use for that particular flight
    (
        SELECT 1
        FROM Passengers P
        INNER JOIN Booking_Passengers BP
            ON P.passenger_id = BP.passenger_id
        INNER JOIN Bookings B
            ON B.booking_id = BP.booking_id
        INNER JOIN Tickets T
            ON T.booking_passenger_id = BP.booking_passenger_id
        WHERE P.passenger_id = @PassengerID
          AND T.ticket_id = @TicketID
          AND T.flight_schedule_id = @FlightScheduleID
    )
    BEGIN
        SELECT
            CAST(NULL AS VARCHAR(100)) AS Passenger_Name,
            CAST(NULL AS INT) AS booking_id,
            CAST(NULL AS DATE) AS booking_date,
            CAST(NULL AS VARCHAR(30)) AS booking_status,
            CAST(NULL AS VARCHAR(30)) AS flight_number,
            CAST(NULL AS VARCHAR(30)) AS ticket_number,
            CAST(NULL AS VARCHAR(30)) AS payment_status,
            CAST(0.00 AS DECIMAL(12,2)) AS Total_Amount,
            CAST('Sorry this record is not available'
                AS NVARCHAR(200)) AS Seat_Allocation_Message;
        RETURN;
    END;
IF EXISTS -- checks whether booking is not confirmed
(
    SELECT 1
    FROM Booking_Passengers BP
    INNER JOIN Bookings B
        ON BP.booking_id = B.booking_id
    INNER JOIN Tickets T
        ON BP.booking_passenger_id = T.booking_passenger_id
    WHERE BP.passenger_id = @PassengerID
      AND T.ticket_id = @TicketID
      AND T.flight_schedule_id = @FlightScheduleID
      AND B.booking_status <> 'CONFIRMED'
)
BEGIN
    SET @Message = 'Booking is not confirmed';
END
ELSE IF dbo.fn_ValidateSeatForFlight -- checks whether seat belongs to the aircraft
        (@FlightScheduleID, @SeatID) = 0
BEGIN
    SET @Message =
    'Invalid Seat: Seat does not belong to this aircraft';
END
ELSE IF EXISTS -- checks whether ticket aleardy has a seat
(
    SELECT 1
    FROM Ticket_Seats
    WHERE ticket_id = @TicketID
)
BEGIN
    SET @Message = 'This ticket already has a seat assigned';
END
ELSE IF EXISTS -- checks whether requested seat is aleardy booked
(
    SELECT 1
    FROM Ticket_Seats
    WHERE flight_schedule_id = @FlightScheduleID
      AND seat_id = @SeatID
)
BEGIN
    SET @Message = 'Seat is already booked';
END
ELSE
BEGIN
    BEGIN TRY
        INSERT INTO Ticket_Seats
        (
            ticket_id,
            flight_schedule_id,
            seat_id
        )
        VALUES
        (
            @TicketID,
            @FlightScheduleID,
            @SeatID
        );
        SET @Message = 'Seat successfully assigned';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() IN (2601, 2627, 50001)
        BEGIN
            SET @Message = 'Seat is already booked';
        END
        ELSE
        BEGIN
            SET @Message = ERROR_MESSAGE();
        END;
    END CATCH
END;


--Test case 1 Successful Seat allocation
EXEC dbo.sp_PassengerBookingAndSeatAllocation @PassengerID = 7, @TicketID = 6, @FlightScheduleID = 6,@SeatID = 23;

-- Test case 2 Ticket aleardy has a seat
EXEC dbo.sp_PassengerBookingAndSeatAllocation
    @PassengerID = 6,
    @TicketID = 6,
    @FlightScheduleID = 6,
    @SeatID = 23;


-- Test case 3 Invalid Seat for the aircraft
EXEC dbo.sp_PassengerBookingAndSeatAllocation
    @PassengerID = 6,
    @TicketID = 6,
    @FlightScheduleID = 6,
    @SeatID = 15;

-- Test case 4 Invalid Passenger or ticket
EXEC dbo.sp_PassengerBookingAndSeatAllocation
    @PassengerID = 999,
    @TicketID = 6,
    @FlightScheduleID = 6,
    @SeatID = 23;